# =============================================================================
# R/jobs/engine.R — standardized background-job engine (P4)
# =============================================================================
#
# Contract (docs/backend-performance.md):
#   submit   -> authenticate + authorize + validate + INSERT queued + 202
#   claim    -> atomic BEGIN IMMEDIATE; one worker owns one job
#   run      -> handler emits progress via jc$progress(); lease refreshes
#               between chunks; state+event always commit in ONE txn
#   crash    -> lease expires; reaper marks interrupted or requeues
#               (resumable && attempt < max_attempts)
#   cancel   -> cancel_requested flag; cooperative between chunks
#   retry    -> NEW job row linked by retry_of_job_id — history kept
#
# State vocabulary (jobs.state — spec): queued, running, waiting,
# cancelling, completed, completed_with_errors, failed, cancelled,
# interrupted.  jobs.status keeps the legacy spelling for the existing UI
# (cops_job_engine_status maps).  A state write ALWAYS pairs with its
# job_events row inside the same transaction — no impossible state/event
# combinations.

# --- tuning knobs (site.yml > env; sane defaults — never fleet-derived) -------

cops_jobs_cfg <- function() {
  env_int <- function(name, default) {
    v <- suppressWarnings(as.integer(Sys.getenv(name, "")))
    if (is.na(v) || v < 1L) default else v
  }
  list(
    worker_max_jobs       = env_int("COPS_WORKER_MAX_JOBS", 4L),
    agent_max_inflight    = env_int("COPS_AGENT_MAX_INFLIGHT", 8L),
    collection_inflight   = env_int("COPS_COLLECTION_MAX_INFLIGHT", 1L),
    snmp_inflight         = env_int("COPS_SNMP_MAX_INFLIGHT", 4L),
    rollout_inflight      = env_int("COPS_ROLLOUT_MAX_INFLIGHT", 10L),
    lease_sec             = env_int("COPS_JOB_LEASE_SEC", 120L),
    heartbeat_sec         = env_int("COPS_JOB_HEARTBEAT_SEC", 10L),
    worker_idle_sec       = env_int("COPS_WORKER_IDLE_SEC", 20L),
    worker_poll_sec       = env_int("COPS_WORKER_POLL_SEC", 2L),
    jobs_retention_days   = env_int("COPS_JOBS_RETENTION_DAYS", 90L),
    events_retention_days = env_int("COPS_JOB_EVENTS_RETENTION_DAYS", 30L),
    retention_batch       = env_int("COPS_JOB_RETENTION_BATCH", 500L)
  )
}

# --- job type registry --------------------------------------------------------
# cap          -> capability required to SUBMIT (checked by the route layer)
# resumable    -> interrupted runs may be requeued at a chunk/item boundary
# cancellable  -> POST cancel is honored between chunks
# chunk_size   -> default items per chunk for fleet workloads
# max_attempts -> automatic retry bound for retryable failures
# inflight_key -> which concurrency cap the type counts against
# implemented  -> FALSE = declared vocabulary, no handler yet (501)

cops_job_type_registry <- function() {
  cfg <- cops_jobs_cfg()
  list(
    # Live-agent inventory sync is local + coalesced (see
    # R/inventory_live_sync.R) — there is no identity.reconcile job.
    "profile.batch" = list(
      cap = "agent:profile:manage", resumable = TRUE,
      cancellable = TRUE, chunk_size = 15L, max_attempts = 1L,
      inflight = 2L, implemented = TRUE,
      child_resync = "cops_profile_job_journal_sync",
      handler = "cops_job_run_profile_batch"),
    "agent.update" = list(
      cap = "agent:update", resumable = TRUE,
      cancellable = FALSE, chunk_size = 1L, max_attempts = 1L,
      inflight = cfg$rollout_inflight, implemented = TRUE,
      handler = "cops_job_run_agent_update"),
    "agent.update_all" = list(
      cap = "agent:update", resumable = TRUE,
      cancellable = TRUE, chunk_size = 10L, max_attempts = 1L,
      inflight = 2L, implemented = TRUE,
      child_resync = "cops_agent_update_journal_sync",
      handler = "cops_job_run_agent_update_all"),
    "collection.full" = list(
      cap = "collection:run", resumable = FALSE,
      cancellable = TRUE, chunk_size = 25L, max_attempts = 1L,
      inflight = cfg$collection_inflight, implemented = TRUE,
      handler = "cops_job_run_collection_full"),
    "collection.node" = list(
      cap = "collection:run", resumable = FALSE,
      cancellable = TRUE, chunk_size = 1L, max_attempts = 1L,
      inflight = cfg$collection_inflight, implemented = TRUE,
      handler = "cops_job_run_collection_node"),
    # Declared-but-unmigrated vocabulary — submit validates + refuses
    # honestly until the handler lands (job_type_unavailable).
    "snmp.poll" = list(
      cap = "sensors:view", resumable = FALSE, cancellable = FALSE,
      chunk_size = 1L, max_attempts = 1L, inflight = cfg$snmp_inflight,
      implemented = FALSE),
    "snmp.poll_all" = list(
      cap = "sensors:view", resumable = FALSE, cancellable = TRUE,
      chunk_size = 25L, max_attempts = 1L, inflight = 1L,
      implemented = FALSE),
    "report.datacenter" = list(
      cap = "reports:read", resumable = TRUE, cancellable = TRUE,
      chunk_size = 1L, max_attempts = 1L, inflight = 1L,
      implemented = FALSE),
    "report.lifecycle" = list(
      cap = "reports:read", resumable = TRUE, cancellable = TRUE,
      chunk_size = 1L, max_attempts = 1L, inflight = 1L,
      implemented = FALSE),
    "inventory.import" = list(
      cap = "inventory:import", resumable = FALSE, cancellable = FALSE,
      chunk_size = 100L, max_attempts = 1L, inflight = 1L,
      implemented = FALSE),
    "inventory.repair" = list(
      cap = "inventory:import", resumable = TRUE, cancellable = TRUE,
      chunk_size = 100L, max_attempts = 1L, inflight = 1L,
      implemented = FALSE),
    "backup.create" = list(
      cap = "backup:manage", resumable = FALSE, cancellable = FALSE,
      chunk_size = 1L, max_attempts = 1L, inflight = 1L,
      implemented = FALSE)
  )
}

cops_job_type <- function(type) {
  type <- tolower(trimws(as.character(type %||% "")[1L]))
  cops_job_type_registry()[[type]]
}

#' Capability required to mutate a job (cancel/retry/delete-class actions):
#' the job TYPE's declared capability, or jobs:manage for legacy/journal
#' rows with no registered type — the same contract the API guard
#' (cops_api_job_action_guard) enforces, shared so the Shiny boundary
#' cannot drift from it.  Pass a pre-fetched job_type to skip the row
#' lookup; returns NULL only when a job_id lookup finds no row.
cops_job_action_cap <- function(job_id = NULL, job_type = NULL) {
  if (is.null(job_type)) {
    con <- tryCatch(cops_job_db(), error = function(e) NULL)
    if (is.null(con)) return(NULL)
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
            add = TRUE)
    row <- tryCatch(DBI::dbGetQuery(con,
      "SELECT job_type FROM jobs WHERE id = ? OR job_id = ? LIMIT 1",
      list(job_id, job_id)), error = function(e) NULL)
    if (is.null(row) || !nrow(row)) return(NULL)
    job_type <- row$job_type[1L]
  }
  spec <- cops_job_type(job_type)
  if (!is.null(spec) && nzchar(cops_or_dash(spec$cap, ""))) spec$cap
  else "jobs:manage"
}

cops_job_now <- function() cops_registry_now()

cops_job_now_epoch <- function() as.numeric(Sys.time())

cops_job_ts_after <- function(sec) {
  format(Sys.time() + sec, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
}

#' Bounded exponential backoff + jitter for automatic retries (2/5/10/20s
#' + up to 25% jitter).  Never infinite — bounded by max_attempts.
cops_job_backoff_sec <- function(attempt) {
  base <- c(2, 5, 10, 20)[min(max(1L, as.integer(attempt)), 4L)]
  base * (1 + stats::runif(1L, 0, 0.25))
}

#' Retryable failure classifier — transport/availability errors retry;
#' semantic failures (invalid input, authz, checksum, identity conflict)
#' never do.
cops_job_retryable_error <- function(msg) {
  m <- tolower(cops_or_dash(msg, ""))
  if (grepl("invalid|denied|forbidden|checksum|conflict|malformed|unknown",
            m)) return(FALSE)
  grepl("timeout|timed out|connect|refused|unreachable|429|503|busy|",
        paste0(" ", m)) ||
    grepl("network|temporar|unavailable|offline|route", m)
}

# --- engine row helpers (never routed through cops_job_row_write — an
# INSERT OR REPLACE would NULL engine columns it does not know) -----------


#' INSERT a new engine job row.  Caller holds the transaction.
cops_engine_job_insert <- function(con, job) {
  DBI::dbExecute(con, paste0(
    "INSERT INTO jobs (id, job_id, parent_job_id, request_id, ",
    "idempotency_key, type, job_type, target, command, actor, ",
    "requested_by, status, state, stage, progress, progress_done, ",
    "progress_total, message, payload_json, created_at, queued_at, ",
    "started_at, updated_at, attempt, max_attempts, next_attempt_at, ",
    "retry_of_job_id, asset_id, cancel_requested) ",
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ",
    "?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"),
    list(
      job$id, job$id, cops_or_dash(job$parent_job_id, ""),
      cops_or_dash(job$request_id, ""), cops_or_dash(job$idempotency_key, ""),
      cops_or_dash(job$type, "engine"), cops_or_dash(job$job_type, ""),
      cops_or_dash(job$target, ""), cops_or_dash(job$command, ""),
      cops_or_dash(job$actor, ""), cops_or_dash(job$actor, ""),
      "queued", "queued", "QUEUED", 0, 0L, 0L,
      cops_job_sanitize(cops_or_dash(job$message, "queued")),
      cops_job_sanitize(as.character(
        jsonlite::toJSON(job$parameters %||% list(), auto_unbox = TRUE))),
      cops_job_now(), cops_job_now(), "", cops_job_now(),
      as.integer(job$attempt %||% 1L), as.integer(job$max_attempts %||% 1L),
      cops_or_dash(job$next_attempt_at, ""),
      cops_or_dash(job$retry_of_job_id, ""),
      cops_or_dash(job$asset_id, ""), 0L))
  invisible(job$id)
}

#' UPDATE engine-owned columns on an existing row — never INSERT OR
#' REPLACE (a full-row rewrite from a partial record would NULL lease,
#' payload, and retry fields).
cops_engine_job_update <- function(con, job_id, fields) {
  if (!length(fields)) return(invisible(FALSE))
  sets <- paste(sprintf("%s = ?", names(fields)), collapse = ", ")
  vals <- lapply(fields, function(v) {
    if (is.null(v)) return(NA_character_)
    if (inherits(v, c("POSIXct", "POSIXt")))
      return(format(v, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC"))
    if (is.numeric(v)) return(v)
    as.character(v)
  })
  DBI::dbExecute(con, sprintf("UPDATE jobs SET %s WHERE id = ?", sets),
                 unname(c(vals, list(job_id))))
  invisible(TRUE)
}

#' State transition + matching event in ONE transaction (spec §7).  Also
#' refreshes the parent rollup when this job is a child — a parent can
#' never be left disagreeing with its children.
cops_engine_job_transition <- function(con, job_id, state, stage = NULL,
                                       message = "", event_type = NULL,
                                       payload = NULL, fields = list()) {
  state <- tolower(as.character(state))
  now <- cops_job_now()
  f <- c(list(state = state, status = cops_job_engine_status(state),
              updated_at = now), fields)
  if (!is.null(stage)) f$stage <- toupper(as.character(stage))
  if (nzchar(message %||% "")) f$message <- cops_job_sanitize(message)
  if (state %in% c("completed", "completed_with_errors", "failed",
                   "cancelled", "interrupted")) {
    f$completed_at <- now
    f$finished_at <- now
    f$lease_until <- ""
    f$worker_id <- ""
    f$cancel_requested <- 0L
  } else if (identical(state, "waiting")) {
    # 'waiting' = dispatched, awaiting externals (children, heartbeat
    # verification).  No worker owns the job — release the lease so the
    # reaper never classifies a parked parent as a dead worker.
    f$lease_until <- ""
    f$worker_id <- ""
    f$worker_pid <- NA
    f$heartbeat_at <- ""
  }
  DBI::dbWithTransaction(con, {
    cops_engine_job_update(con, job_id, f)
    cops_job_event(job_id,
      event_type = cops_or_dash(event_type, state), stage = f$stage %||% "",
      message = message, payload = payload, con = con)
  })
  pid <- tryCatch(DBI::dbGetQuery(con,
    "SELECT parent_job_id FROM jobs WHERE id = ?",
    list(job_id))$parent_job_id[1L], error = function(e) "")
  if (nzchar(cops_or_dash(pid, "")))
    tryCatch(cops_jobs_parent_refresh(con, pid), error = function(e)
      cops_swallow_log("job parent rollup", e))
  invisible(TRUE)
}

# --- submission --------------------------------------------------------------

#' Standardized job submission: validate -> dedupe -> INSERT queued +
#' queued event in one txn -> kick the worker pool.  Returns
#' list(ok, job_id, state, duplicate) or list(ok=FALSE, error...).
cops_job_submit <- function(type, parameters = list(), actor = "",
                            request_id = "", idempotency_key = "",
                            parent_job_id = "", asset_id = "",
                            target = "", command = "",
                            max_attempts = NULL) {
  spec <- cops_job_type(type)
  if (is.null(spec)) {
    return(list(ok = FALSE, error = "invalid_request",
                message = sprintf("unknown job type '%s'", type)))
  }
  if (!isTRUE(spec$implemented)) {
    return(list(ok = FALSE, error = "job_type_unavailable",
                message = sprintf("job type '%s' is declared but not yet implemented", type)))
  }
  type <- tolower(trimws(as.character(type)))
  idem <- as.character(idempotency_key %||% "")[1L]
  actor <- cops_or_dash(actor, "")
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con)) {
    return(list(ok = FALSE, error = "store_unavailable",
                message = "jobs database unavailable"))
  }
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
          add = TRUE)
  job_id <- sprintf("job-%s-%s",
                    gsub("[^a-z0-9]+", "-", type),
                    substr(cops_registry_sha256(paste(
                      actor, type, idem, runif(1L), Sys.time())), 1L, 10L))
  duplicate_of <- NULL
  ok <- FALSE
  err <- NULL
  tx_ok <- tryCatch({
    DBI::dbExecute(con, "BEGIN IMMEDIATE")
    if (nzchar(idem)) {
      dup <- DBI::dbGetQuery(con, paste0(
        "SELECT id, state FROM jobs WHERE actor = ? AND job_type = ? ",
        "AND idempotency_key = ? AND lower(state) IN (",
        paste0("'", COPS_JOB_ACTIVE_STATES, "'", collapse = ","),
        ") LIMIT 1"), list(actor, type, idem))
      if (nrow(dup)) {
        duplicate_of <- as.character(dup$id[1L])
        stop(".__duplicate__.")
      }
    }
    cops_engine_job_insert(con, list(
      id = job_id, job_type = type, parameters = parameters,
      actor = actor, request_id = request_id, idempotency_key = idem,
      parent_job_id = parent_job_id, asset_id = asset_id,
      target = target,
      command = cops_or_dash(command, toupper(type)),
      attempt = 1L,
      max_attempts = as.integer(max_attempts %||% spec$max_attempts %||% 1L)))
    cops_job_event(job_id, event_type = "queued", stage = "QUEUED",
                   message = sprintf("job accepted (%s)", type),
                   con = con)
    TRUE
  }, error = function(e) {
    if (identical(conditionMessage(e), ".__duplicate__.")) return(TRUE)
    err <<- conditionMessage(e); FALSE
  })
  # COMMIT/ROLLBACK failures report instead of escaping — a busy or
  # broken store is a store_error result, not a thrown condition (this
  # function's contract is list(ok=...) for every failure mode).
  if (isTRUE(tx_ok)) {
    tx_ok <- tryCatch({ DBI::dbExecute(con, "COMMIT"); TRUE },
                      error = function(e) {
                        err <<- conditionMessage(e); FALSE })
  }
  if (!isTRUE(tx_ok))
    tryCatch(DBI::dbExecute(con, "ROLLBACK"), error = function(e) NULL)
  if (!is.null(duplicate_of)) {
    row <- cops_job_get(duplicate_of)
    return(list(ok = TRUE, duplicate = TRUE, job_id = duplicate_of,
                state = cops_or_dash(row$state, "queued")))
  }
  if (!isTRUE(tx_ok)) {
    return(list(ok = FALSE, error = "store_error",
                message = cops_or_dash(err, "job insert failed")))
  }
  kick_err <- NULL
  tryCatch(cops_jobs_kick(), error = function(e) {
    kick_err <<- conditionMessage(e)
    cops_swallow_log("jobs worker kick", e)
  })
  res <- list(ok = TRUE, job_id = job_id, state = "queued")
  if (!is.null(kick_err)) res$worker_spawn_error <- kick_err
  res
}

# --- worker pool -------------------------------------------------------------

#' Register/heartbeat a worker process row.  worker liveness = fresh
#' heartbeat_at; lease_until bounds how long a dead worker's in-flight
#' job is trusted before the reaper takes it.
cops_worker_register <- function(con, worker_id) {
  now <- cops_job_now()
  DBI::dbExecute(con, paste0(
    "INSERT OR REPLACE INTO job_workers ",
    "(worker_id, pid, host, job_id, started_at, heartbeat_at, lease_until) ",
    "VALUES (?, ?, ?, '', COALESCE((SELECT started_at FROM job_workers ",
    "WHERE worker_id = ?), ?), ?, ?)"),
    list(worker_id, Sys.getpid(), cops_or_dash(Sys.info()[["nodename"]], ""),
         worker_id, now, now,
         cops_job_ts_after(cops_jobs_cfg()$lease_sec * 2)))
  invisible(TRUE)
}

cops_worker_heartbeat <- function(con, worker_id, job_id = NULL) {
  now <- cops_job_now()
  DBI::dbExecute(con,
    "UPDATE job_workers SET heartbeat_at = ?, lease_until = ?,
     job_id = COALESCE(?, job_id) WHERE worker_id = ?",
    list(now, cops_job_ts_after(cops_jobs_cfg()$lease_sec * 2),
         job_id, worker_id))
  invisible(TRUE)
}

cops_worker_deregister <- function(con, worker_id) {
  tryCatch(DBI::dbExecute(con,
    "DELETE FROM job_workers WHERE worker_id = ?", list(worker_id)),
    error = function(e) NULL)
  invisible(TRUE)
}

#' Live worker count — fresh heartbeat within the lease window.
cops_workers_active <- function(con) {
  cfg <- cops_jobs_cfg()
  cutoff <- format(Sys.time() - cfg$lease_sec * 2,
                   "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
  n <- tryCatch(DBI::dbGetQuery(con,
    "SELECT COUNT(*) n FROM job_workers WHERE heartbeat_at > ?",
    list(cutoff))$n[1L], error = function(e) 0L)
  as.integer(n %||% 0L)
}

#' Queue depth — queued jobs whose retry delay has elapsed.
cops_jobs_queue_depth <- function(con) {
  now <- cops_job_now()
  n <- tryCatch(DBI::dbGetQuery(con,
    "SELECT COUNT(*) n FROM jobs WHERE state = 'queued'
     AND (next_attempt_at IS NULL OR next_attempt_at = ''
          OR next_attempt_at <= ?)", list(now))$n[1L],
    error = function(e) 0L)
  as.integer(n %||% 0L)
}

#' Backpressure-aware kick: spawn a detached worker only while live
#' workers < min(queue need, COPS_WORKER_MAX_JOBS).  Never scales on
#' fleet size; idle workers exit on their own.
cops_jobs_kick <- function() {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con)) return(invisible(FALSE))
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
          add = TRUE)
  cfg <- cops_jobs_cfg()
  need <- min(cops_jobs_queue_depth(con), cfg$worker_max_jobs)
  live <- cops_workers_active(con)
  if (live >= need) return(invisible(FALSE))
  script <- file.path(tryCatch(cops_site()$app_dir, error = function(e) ""),
                      "bin", "cops-jobs-worker")
  if (!nzchar(script) || !file.exists(script)) {
    script <- file.path(getwd(), "bin", "cops-jobs-worker")
  }
  if (!file.exists(script)) return(invisible(FALSE))
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), paste0("cops-jobs-worker-", stamp))
  cops_start_background(sprintf("Rscript %s", shQuote(script)),
                        paste0(base, ".out"), paste0(base, ".err"),
                        paste0(base, ".pid"))
  invisible(TRUE)
}

#' Atomic job claim — BEGIN IMMEDIATE serializes concurrent workers; the
#' first eligible queued row (FIFO by queued_at, honoring per-type
#' inflight caps and next_attempt_at backoff) is marked running with the
#' worker's lease in the same txn.  Two workers can never own one job.
cops_jobs_claim <- function(con, worker_id) {
  cfg <- cops_jobs_cfg()
  now <- cops_job_now()
  claimed <- NULL
  claim_err <- NULL
  ok <- tryCatch({
    DBI::dbExecute(con, "BEGIN IMMEDIATE")
    cand <- DBI::dbGetQuery(con,
      "SELECT id, job_type, attempt, max_attempts, queued_at FROM jobs
       WHERE state = 'queued' AND COALESCE(job_type,'') != ''
       AND (next_attempt_at IS NULL OR next_attempt_at = ''
            OR next_attempt_at <= ?)
       ORDER BY queued_at LIMIT 25", list(now))
    if (nrow(cand)) {
      types <- cops_job_type_registry()
      for (i in seq_len(nrow(cand))) {
        jt <- tolower(cops_or_dash(cand$job_type[i], ""))
        spec <- types[[jt]]
        cap <- if (!is.null(spec)) spec$inflight else cfg$agent_max_inflight
        running_same <- DBI::dbGetQuery(con,
          "SELECT COUNT(*) n FROM jobs WHERE job_type = ?
           AND state IN ('running','cancelling')", list(jt))$n[1L]
        if (as.integer(running_same) >= cap) next
        jid <- as.character(cand$id[i])
        qat <- suppressWarnings(as.POSIXct(
          cops_or_dash(cand$queued_at[i], ""),
          format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
        qwait <- if (is.na(qat)) NA_real_ else
          as.numeric(difftime(Sys.time(), qat, units = "secs")) * 1000
        n <- DBI::dbExecute(con,
          "UPDATE jobs SET state = 'running', status = 'running',
           stage = 'STARTING', worker_id = ?, worker_pid = ?,
           started_at = ?, heartbeat_at = ?, lease_until = ?,
           updated_at = ?, queue_wait_ms = ?
           WHERE id = ? AND state = 'queued'",
          list(worker_id, Sys.getpid(), now, now,
               cops_job_ts_after(cfg$lease_sec), now, qwait, jid))
        if (n == 1L) {
          claimed <- jid
          cops_job_event(jid, event_type = "started", stage = "STARTING",
            message = sprintf("claimed by %s", worker_id), con = con)
          break
        }
      }
    }
    TRUE
  }, error = function(e) { claim_err <<- conditionMessage(e); FALSE })
  if (isTRUE(ok)) {
    ok <- tryCatch({ DBI::dbExecute(con, "COMMIT"); TRUE },
                   error = function(e) {
                     claim_err <<- conditionMessage(e); FALSE })
  }
  if (!isTRUE(ok))
    tryCatch(DBI::dbExecute(con, "ROLLBACK"), error = function(e) NULL)
  if (!is.null(claim_err))
    message(sprintf("[jobs] claim failed for worker %s: %s",
                    worker_id, claim_err))
  claimed
}


#' TRUE when cancellation has been requested for a job — handlers check
#' this between chunks (cooperative; no kill -9).
cops_job_cancel_requested <- function(con, job_id) {
  v <- tryCatch(DBI::dbGetQuery(con,
    "SELECT cancel_requested FROM jobs WHERE id = ?",
    list(job_id))$cancel_requested[1L], error = function(e) 0L)
  isTRUE(as.integer(v %||% 0L) == 1L)
}

# --- recovery ----------------------------------------------------------------

#' Reap stale leases: running/cancelling jobs whose lease expired are
#' classified 'interrupted' — then resumable types with attempts left are
#' requeued (attempt+1, backoff) instead of dying blind.  Destructive /
#' non-resumable types fail honestly and are never auto-restarted.
cops_jobs_reap <- function(con) {
  now <- cops_job_now()
  stale <- tryCatch(DBI::dbGetQuery(con,
    "SELECT id, job_type, attempt, max_attempts, parent_job_id FROM jobs
     WHERE state IN ('running','cancelling') AND lease_until != ''
     AND lease_until < ?", list(now)), error = function(e) NULL)
  if (is.null(stale) || !nrow(stale)) return(invisible(0L))
  types <- cops_job_type_registry()
  n <- 0L
  for (i in seq_len(nrow(stale))) {
    jid <- as.character(stale$id[i])
    jt <- tolower(cops_or_dash(stale$job_type[i], ""))
    spec <- types[[jt]]
    att <- as.integer(stale$attempt[i] %||% 1L)
    mx <- as.integer(stale$max_attempts[i] %||% 1L)
    resumable <- isTRUE(spec$resumable) && att < mx
    if (resumable) {
      cops_engine_job_transition(con, jid, "queued", stage = "RETRY",
        event_type = "retry",
        message = sprintf("worker lease expired — requeued (attempt %d)",
                          att + 1L),
        fields = list(attempt = att + 1L,
                      next_attempt_at = cops_job_ts_after(
                        cops_job_backoff_sec(att)),
                      worker_id = "", worker_pid = NA, lease_until = "",
                      heartbeat_at = ""))
    } else {
      cops_engine_job_transition(con, jid, "interrupted",
        stage = "INTERRUPTED", event_type = "interrupted",
        message = "worker lease expired — job interrupted",
        fields = list(worker_id = "", worker_pid = NA, lease_until = "",
                      heartbeat_at = "", error_code = "WORKER_LOST"))
    }
    n <- n + 1L
  }
  invisible(n)
}

#' Dead-worker reaping for the registry table.
cops_workers_reap <- function(con) {
  now <- cops_job_now()
  tryCatch(DBI::dbExecute(con,
    "DELETE FROM job_workers WHERE lease_until != '' AND lease_until < ?",
    list(now)), error = function(e) NULL)
  invisible(TRUE)
}

# --- parent rollup -----------------------------------------------------------

#' Zero-children recovery for a non-terminal parent.  Parents whose
#' children are mirrors of an authoritative subsystem ledger
#' (agent.update_all -> registry update_jobs, profile.batch ->
#' profile_jobs) can lose their ledger rows to a terminal-record purge
#' while still active — the subsystem ledger survives every jobs-table
#' purge, so rebuild the mirror before declaring the parent childless.
#' A cancelling parent with genuinely nothing in flight seals
#' 'cancelled' here; queued/running parents are left alone because a
#' live handler may still dispatch children.
cops_jobs_parent_recover_children <- function(con, parent_id) {
  prow <- tryCatch(DBI::dbGetQuery(con,
    "SELECT job_type, state, cancel_requested FROM jobs WHERE id = ?",
    list(parent_id)), error = function(e) NULL)
  if (is.null(prow) || !nrow(prow)) return(NULL)
  pstate <- tolower(cops_or_dash(prow$state[1L], ""))
  if (pstate %in% COPS_JOB_TERMINAL_STATES) return(NULL)
  spec <- cops_job_type(prow$job_type[1L])
  resync <- cops_or_dash(spec$child_resync, "")
  if (nzchar(resync) && exists(resync, mode = "function")) {
    tryCatch(get(resync, mode = "function")(con, parent_id),
             error = function(e) NULL)
    kids <- tryCatch(DBI::dbGetQuery(con,
      "SELECT state, status, progress FROM jobs WHERE parent_job_id = ?",
      list(parent_id)), error = function(e) NULL)
    if (!is.null(kids) && nrow(kids)) return(kids)
  }
  if (identical(pstate, "cancelling") ||
      isTRUE(as.integer(prow$cancel_requested[1L] %||% 0L) == 1L)) {
    tryCatch(cops_engine_job_transition(con, parent_id, "cancelled",
      stage = "CANCELLED", event_type = "cancelled",
      message = "cancelled — no ledger children in flight"),
      error = function(e) cops_swallow_log("job cancelled seal", e))
  }
  NULL
}

#' Recompute a parent job's progress/state from its children and seal it
#' when every child is terminal.  Terminal aggregation is deterministic:
#'   all terminal + any failed    -> completed_with_errors
#'   all terminal + all failed    -> failed
#'   all terminal + any cancelled -> completed_with_errors (cancelled
#'                                  counts toward done — never hangs)
#'   otherwise                    -> running / waiting
cops_jobs_parent_refresh <- function(con, parent_id) {
  kids <- tryCatch(DBI::dbGetQuery(con,
    "SELECT state, status, progress FROM jobs WHERE parent_job_id = ?",
    list(parent_id)), error = function(e) NULL)
  if (is.null(kids) || !nrow(kids)) {
    kids <- cops_jobs_parent_recover_children(con, parent_id)
    if (is.null(kids) || !nrow(kids)) return(invisible(FALSE))
  }
  states <- tolower(vapply(seq_len(nrow(kids)), function(i)
    cops_or_dash(kids$state[i], kids$status[i]), ""))
  terminal <- states %in% COPS_JOB_TERMINAL_STATES
  total <- length(states)
  done <- sum(terminal)
  failed <- sum(states %in% c("failed", "timeout", "unconfirmed",
                              "rolled_back", "interrupted"))
  cancelled <- sum(states %in% c("cancelled", "canceled"))
  prog <- if (total) mean(vapply(seq_len(nrow(kids)), function(i)
    suppressWarnings(as.numeric(kids$progress[i] %||% 0)), numeric(1)),
    na.rm = TRUE) else 0
  if (is.na(prog)) prog <- 0
  now <- cops_job_now()
  # Sealing requires dispatch to be finished — during DISPATCHING the
  # handler is still creating children, so "all current children
  # terminal" can be true transiently at a chunk-boundary flush and
  # would seal the parent mid-sweep (observed live: parent went
  # completed_with_errors at 110/287 while dispatch continued).  A
  # parent whose worker dies mid-dispatch is reaped on lease expiry —
  # it must not seal as a child rollup either way.
  prow_stage <- tryCatch(toupper(cops_or_dash(DBI::dbGetQuery(con,
    "SELECT stage FROM jobs WHERE id = ?", list(parent_id))$stage[1L],
    "")), error = function(e) "")
  dispatching <- identical(prow_stage, "DISPATCHING")
  if (done == total && !dispatching) {
    # A cancelled parent seals 'cancelled' — children that already
    # committed keep their terminal state; the parent records the
    # operator's intent, not a synthetic success.
    prow <- tryCatch(DBI::dbGetQuery(con,
      "SELECT state, cancel_requested FROM jobs WHERE id = ?",
      list(parent_id)), error = function(e) NULL)
    was_cancelled <- !is.null(prow) && nrow(prow) &&
      (identical(tolower(cops_or_dash(prow$state[1L], "")), "cancelling") ||
       isTRUE(as.integer(prow$cancel_requested[1L] %||% 0L) == 1L))
    final <- if (isTRUE(was_cancelled)) "cancelled"
             else if (failed == total) "failed"
             else if (failed > 0L || cancelled > 0L) "completed_with_errors"
             else "completed"
    cops_engine_job_update(con, parent_id, list(
      state = final, status = cops_job_engine_status(final),
      stage = toupper(final), progress = 1,
      progress_done = done, progress_total = total,
      completed_at = now, finished_at = now, updated_at = now,
      message = sprintf("%d/%d children terminal (%d failed, %d cancelled)",
                        done, total, failed, cancelled)))
    cops_job_event(parent_id, event_type = final, stage = toupper(final),
      message = sprintf("all children terminal — %d/%d (%d failed)",
                        done, total, failed), con = con)
  } else {
    cur <- tryCatch(DBI::dbGetQuery(con,
      "SELECT state FROM jobs WHERE id = ?", list(parent_id))$state[1L],
      error = function(e) "running")
    # A waiting parent stays waiting until children seal it; running
    # stays running.  Progress/messages still refresh.
    if (!tolower(cops_or_dash(cur, "")) %in% COPS_JOB_TERMINAL_STATES) {
      cops_engine_job_update(con, parent_id, list(
        progress = prog, progress_done = done, progress_total = total,
        updated_at = now,
        message = sprintf("%d/%d children done", done, total)))
    }
  }
  invisible(TRUE)
}

# Deferred parent rollup — a fleet fanout (agent.update_all,
# profile.batch) mirrors every child transition into the journal, and
# refreshing the parent rollup per write repeated the child-scan +
# parent-update thousands of times per dispatch loop.  A dispatch
# handler marks its own parent deferred; mirror writers skip the
# per-write refresh, and the handler flushes once per chunk boundary
# plus once at the end.  Deferral is per-process and only ever set by
# the dispatching worker itself — reconcilers and other writers still
# refresh immediately, so the last terminal child always seals the
# parent.
.cops_jobs_parent_deferred <- new.env(parent = emptyenv())

cops_jobs_parent_defer <- function(parent_id) {
  pid <- cops_or_dash(parent_id, "")
  if (nzchar(pid)) assign(pid, TRUE, envir = .cops_jobs_parent_deferred)
  invisible(TRUE)
}

cops_jobs_parent_undefer <- function(parent_id) {
  pid <- cops_or_dash(parent_id, "")
  if (nzchar(pid) && exists(pid, envir = .cops_jobs_parent_deferred))
    rm(list = pid, envir = .cops_jobs_parent_deferred)
  invisible(TRUE)
}

cops_jobs_parent_is_deferred <- function(parent_id) {
  pid <- cops_or_dash(parent_id, "")
  nzchar(pid) && isTRUE(.cops_jobs_parent_deferred[[pid]] %||% FALSE)
}

#' Refresh every deferred parent once and clear the marks — called at
#' chunk boundaries and on handler exit.  Failures stay non-fatal:
#' refresh_waiting_parents + child_resync rebuild anything missed.
cops_jobs_parent_flush <- function() {
  pids <- ls(envir = .cops_jobs_parent_deferred)
  if (!length(pids)) return(invisible(0L))
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  for (pid in pids) {
    if (!is.null(con))
      tryCatch(cops_jobs_parent_refresh(con, pid),
               error = function(e) cops_swallow_log("job parent flush", e))
    cops_jobs_parent_undefer(pid)
  }
  if (!is.null(con))
    tryCatch(DBI::dbDisconnect(con), error = function(e) NULL)
  invisible(length(pids))
}

#' Sweep pass for parents whose children changed outside the engine's
#' txn path (e.g. rollout-tick mirrors update_jobs -> jobs rows).  Cheap:
#' non-terminal parents that HAVE children are recomputed, plus
#' mirror-ledger parent types (child_resync) even when childless — a
#' purge can remove their mirror rows entirely, and refresh is what
#' rebuilds + seals them.
cops_jobs_refresh_waiting_parents <- function(con) {
  terminal <- paste0("'", COPS_JOB_TERMINAL_STATES, "'", collapse = ",")
  mirror_types <- names(Filter(function(s)
    nzchar(cops_or_dash(s$child_resync, "")), cops_job_type_registry()))
  mirror_sql <- if (length(mirror_types)) sprintf(
    " UNION SELECT id AS p FROM jobs WHERE job_type IN (%s)",
    paste0("'", gsub("[^A-Za-z0-9._:-]", "", mirror_types), "'",
           collapse = ",")) else ""
  parents <- tryCatch(DBI::dbGetQuery(con, sprintf(
    "SELECT DISTINCT p FROM (
       SELECT parent_job_id AS p FROM jobs WHERE parent_job_id != ''%s)
     WHERE p IN (SELECT id FROM jobs WHERE lower(state) NOT IN (%s))",
    mirror_sql, terminal)), error = function(e) NULL)
  if (is.null(parents) || !nrow(parents)) return(invisible(0L))
  for (p in parents$p)
    tryCatch(cops_jobs_parent_refresh(con, p), error = function(e)
      cops_swallow_log("job waiting-parent refresh", e))
  invisible(nrow(parents))
}

# --- cancel / retry ------------------------------------------------------------

#' Cooperative cancel: queued -> cancelled immediately; running/waiting ->
#' cancel_requested + 'cancelling' so the handler exits at the next chunk
#' boundary; terminal -> refused.
cops_job_cancel <- function(job_id, actor = "") {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con))
    return(list(ok = FALSE, error = "store_unavailable",
                message = "jobs database unavailable"))
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
          add = TRUE)
  row <- tryCatch(DBI::dbGetQuery(con,
    "SELECT id, state, job_type FROM jobs WHERE id = ? OR job_id = ?
     LIMIT 1", list(job_id, job_id)), error = function(e) NULL)
  if (is.null(row) || !nrow(row))
    return(list(ok = FALSE, error = "not_found", message = "unknown job"))
  jid <- as.character(row$id[1L])
  st <- tolower(cops_or_dash(row$state[1L], ""))
  spec <- cops_job_type(row$job_type[1L])
  if (st %in% COPS_JOB_TERMINAL_STATES)
    return(list(ok = FALSE, error = "invalid_state",
                message = sprintf("job already %s", st)))
  # Plain journal/mirror rows carry no engine type — no worker owns them,
  # so a cooperative flag would park them in 'cancelling' forever.  Their
  # own subsystem (update service, profile ledger) stays authoritative.
  if (is.null(spec))
    return(list(ok = FALSE, error = "not_engine_job",
                message = "job is not engine-managed — cancel through its owning subsystem"))
  if (!isTRUE(spec$cancellable))
    return(list(ok = FALSE, error = "not_cancellable",
                message = sprintf("job type '%s' is not cancellable",
                                  row$job_type[1L])))
  if (identical(st, "queued")) {
    cops_engine_job_transition(con, jid, "cancelled", stage = "CANCELLED",
      event_type = "cancelled", message = sprintf("cancelled by %s", actor))
    return(list(ok = TRUE, job_id = jid, state = "cancelled"))
  }
  cops_engine_job_update(con, jid, list(cancel_requested = 1L,
                                        updated_at = cops_job_now()))
  cops_engine_job_transition(con, jid, "cancelling", stage = "CANCELLING",
    event_type = "cancelling",
    message = sprintf("cancel requested by %s — exits at next chunk boundary",
                      actor))
  # Cascade: queued children are cancelled outright (never dispatched);
  # in-flight children get the cooperative flag — their own loops check
  # between units.  Node-side work already committed is never killed.
  kids <- tryCatch(DBI::dbGetQuery(con,
    "SELECT id, state FROM jobs WHERE parent_job_id = ?",
    list(jid)), error = function(e) NULL)
  if (!is.null(kids) && nrow(kids)) {
    for (i in seq_len(nrow(kids))) {
      ks <- tolower(cops_or_dash(kids$state[i], ""))
      if (ks %in% COPS_JOB_TERMINAL_STATES) next
      if (identical(ks, "queued")) {
        tryCatch(cops_engine_job_transition(con, kids$id[i], "cancelled",
          stage = "CANCELLED", event_type = "cancelled",
          message = "parent cancelled"), error = function(e) {
            cops_swallow_log("job cancel cascade", e)
            tryCatch(cops_job_event(jid, event_type = "warning",
              stage = "CANCELLING",
              message = sprintf("cancel cascade failed for child %s: %s",
                                kids$id[i], conditionMessage(e)),
              con = con), error = function(e2) NULL)
            NULL
          })
      } else {
        tryCatch(cops_engine_job_update(con, kids$id[i], list(
          cancel_requested = 1L, updated_at = cops_job_now())),
          error = function(e) {
            cops_swallow_log("job cancel cascade flag", e)
            tryCatch(cops_job_event(jid, event_type = "warning",
              stage = "CANCELLING",
              message = sprintf("cancel flag failed for child %s: %s",
                                kids$id[i], conditionMessage(e)),
              con = con), error = function(e2) NULL)
            NULL
          })
      }
    }
  }
  list(ok = TRUE, job_id = jid, state = "cancelling")
}

#' Explicit retry: a NEW job row linked by retry_of_job_id — the original
#' history is never erased.
cops_job_retry <- function(job_id, actor = "") {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con))
    return(list(ok = FALSE, error = "store_unavailable",
                message = "jobs database unavailable"))
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
          add = TRUE)
  row <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM jobs WHERE id = ? OR job_id = ? LIMIT 1",
    list(job_id, job_id)), error = function(e) NULL)
  if (is.null(row) || !nrow(row))
    return(list(ok = FALSE, error = "not_found", message = "unknown job"))
  j <- as.list(row[1L, , drop = FALSE])
  st <- tolower(cops_or_dash(j$state, j$status))
  if (!(st %in% COPS_JOB_TERMINAL_STATES))
    return(list(ok = FALSE, error = "invalid_state",
                message = "only terminal jobs can be retried"))
  params <- tryCatch(jsonlite::fromJSON(
    cops_or_dash(j$payload_json, "{}"), simplifyVector = FALSE),
    error = function(e) list())
  # Retry lineage: the original job id becomes the shared group key so
  # handlers that dedup by ledger group (profile.batch) reuse their
  # existing rows instead of doubling them across retries.
  if (is.null(params$group_id) || !nzchar(cops_or_dash(params$group_id, "")))
    params$group_id <- as.character(j$id)
  res <- cops_job_submit(
    cops_or_dash(j$job_type, j$type), parameters = params, actor = actor,
    parent_job_id = cops_or_dash(j$parent_job_id, ""),
    asset_id = cops_or_dash(j$asset_id, ""),
    target = cops_or_dash(j$target, ""))
  if (isTRUE(res$ok) && nzchar(res$job_id)) {
    con2 <- tryCatch(cops_job_db(), error = function(e) NULL)
    if (!is.null(con2)) {
      tryCatch({
        cops_engine_job_update(con2, res$job_id,
          list(retry_of_job_id = as.character(j$id)))
      }, error = function(e) cops_swallow_log("job retry lineage", e),
        finally = {
        tryCatch(DBI::dbDisconnect(con2), error = function(e) NULL)
      })
    }
  }
  res
}

#' Delete a single terminal job record + its events.  Active/queued rows
#' are refused — cancel first, then delete.  Batched subselects keep the
#' transaction short, matching the retention sweep.
cops_job_delete <- function(job_id, actor = "") {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con))
    return(list(ok = FALSE, error = "store_unavailable",
                message = "jobs database unavailable"))
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
          add = TRUE)
  row <- tryCatch(DBI::dbGetQuery(con,
    "SELECT id, state, status FROM jobs WHERE id = ? OR job_id = ? LIMIT 1",
    list(job_id, job_id)), error = function(e) NULL)
  if (is.null(row) || !nrow(row))
    return(list(ok = FALSE, error = "not_found", message = "unknown job"))
  jid <- as.character(row$id[1L])
  st <- tolower(cops_or_dash(row$state[1L], row$status[1L]))
  if (!(st %in% COPS_JOB_TERMINAL_STATES))
    return(list(ok = FALSE, error = "invalid_state",
                message = "only terminal job records can be deleted — cancel first"))
  err <- tryCatch({
    DBI::dbExecute(con, "DELETE FROM job_events WHERE job_id = ?", list(jid))
    DBI::dbExecute(con, "DELETE FROM jobs WHERE id = ?", list(jid))
    # Children keep their history; they only lose the parent link label.
    DBI::dbExecute(con,
      "UPDATE jobs SET parent_job_id = NULL WHERE parent_job_id = ?",
      list(jid))
    NULL
  }, error = function(e) conditionMessage(e))
  if (!is.null(err))
    return(list(ok = FALSE, error = "delete_failed", message = err))
  tryCatch(cops_audit_log("job_record_delete", target = jid,
                          result = "ok",
                          actor = cops_or_dash(actor, "user")),
           error = function(e) NULL)
  list(ok = TRUE, job_id = jid)
}

#' Clear ALL terminal ledger records (jobs + events) in bounded batches —
#' the operator "clear job records" action.  Active and queued rows are
#' never touched; per-batch LIMIT keeps each transaction short.
cops_jobs_clear_terminal <- function(actor = "", batch = NULL) {
  con <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(con))
    return(list(ok = FALSE, error = "store_unavailable",
                message = "jobs database unavailable"))
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
          add = TRUE)
  cfg <- cops_jobs_cfg()
  if (is.null(batch)) batch <- cfg$retention_batch
  terminal <- paste0("'", COPS_JOB_TERMINAL_STATES, "'", collapse = ",")
  # Terminal rows purge regardless of parent state — a live parent keeps
  # at least one non-terminal child for its rollup; childless parents get
  # a post-delete refresh (mirror resync or cancel seal).
  purg <- cops_jobs_purgeable_where(terminal)
  purged <- 0L
  repeat {
    n <- tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM job_events WHERE job_id IN (
         SELECT j.id FROM jobs j WHERE %s
         LIMIT %d)", purg, batch)), error = function(e) {
      cops_swallow_log("job clear events purge", e); -1L })
    if (!isTRUE(n > 0L)) break
    purged <- purged + n
    if (n < batch) break
  }
  repeat {
    victims <- tryCatch(DBI::dbGetQuery(con, sprintf(
      "SELECT j.id, j.parent_job_id FROM jobs j WHERE %s LIMIT %d",
      purg, batch)), error = function(e) NULL)
    if (is.null(victims) || !nrow(victims)) break
    n <- tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM jobs WHERE id IN (%s)",
      paste(DBI::dbQuoteString(con, victims$id), collapse = ","))),
      error = function(e) {
        cops_swallow_log("job clear jobs purge", e); -1L })
    if (!isTRUE(n > 0L)) break
    purged <- purged + n
    cops_jobs_refresh_parents(con, victims$parent_job_id)
    if (n < batch) break
  }
  repeat {
    n <- tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM job_events WHERE id IN (
         SELECT e.id FROM job_events e LEFT JOIN jobs j ON j.id = e.job_id
         WHERE j.id IS NULL LIMIT %d)", batch)), error = function(e) {
      cops_swallow_log("job clear orphan events purge", e); -1L })
    if (!isTRUE(n > 0L)) break
    purged <- purged + n
    if (n < batch) break
  }
  tryCatch(cops_audit_log("job_records_clear", target = "terminal",
                          result = sprintf("purged %d rows", purged),
                          actor = cops_or_dash(actor, "user")),
           error = function(e) NULL)
  list(ok = TRUE, purged = purged)
}

# --- retention ---------------------------------------------------------------

#' Bounded retention: old TERMINAL jobs and old events are deleted in
#' fixed-size batches — never one giant DELETE, never a VACUUM during
#' active operation.
cops_jobs_retention <- function(con) {
  cfg <- cops_jobs_cfg()
  job_cut <- format(Sys.time() - cfg$jobs_retention_days * 86400,
                    "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
  ev_cut  <- format(Sys.time() - cfg$events_retention_days * 86400,
                    "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
  terminal <- paste0("'", COPS_JOB_TERMINAL_STATES, "'", collapse = ",")
  batch <- cfg$retention_batch
  purged <- 0L
  repeat {
    n <- tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM job_events WHERE id IN (
         SELECT id FROM job_events WHERE created_at < ? LIMIT %d)",
      batch), list(ev_cut)), error = function(e) {
      cops_swallow_log("job retention events purge", e); -1L })
    if (!isTRUE(n > 0L)) break
    purged <- purged + n
    if (n < batch) break
  }
  repeat {
    victims <- tryCatch(DBI::dbGetQuery(con, sprintf(
      "SELECT j.id, j.parent_job_id FROM jobs j WHERE %s
         AND COALESCE(j.completed_at, j.finished_at, j.updated_at) < ?
         LIMIT %d", cops_jobs_purgeable_where(terminal), batch),
      list(job_cut)), error = function(e) NULL)
    if (is.null(victims) || !nrow(victims)) break
    n <- tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM jobs WHERE id IN (%s)",
      paste(DBI::dbQuoteString(con, victims$id), collapse = ","))),
      error = function(e) {
        cops_swallow_log("job retention jobs purge", e); -1L })
    if (!isTRUE(n > 0L)) break
    purged <- purged + n
    cops_jobs_refresh_parents(con, victims$parent_job_id)
    if (n < batch) break
  }
  # Orphaned events (job row already purged) — bounded too.
  repeat {
    n <- tryCatch(DBI::dbExecute(con, sprintf(
      "DELETE FROM job_events WHERE id IN (
         SELECT e.id FROM job_events e LEFT JOIN jobs j ON j.id = e.job_id
         WHERE j.id IS NULL LIMIT %d)", batch)), error = function(e) {
      cops_swallow_log("job retention orphan events purge", e); -1L })
    if (!isTRUE(n > 0L)) break
    purged <- purged + n
    if (n < batch) break
  }
  invisible(purged)
}

# --- worker loop + job context -------------------------------------------------

#' The handler-visible job context.  jc$progress() is the ONLY way
#' handlers report forward motion — it refreshes the lease, appends the
#' event, and enforces the network-outside-txn rule by keeping DB writes
#' short and discrete.
cops_job_context <- function(con, job_row) {
  jc <- new.env(parent = emptyenv())
  jc$job_id <- as.character(job_row$id)
  jc$type <- tolower(cops_or_dash(job_row$job_type, job_row$type))
  jc$actor <- cops_or_dash(job_row$actor, "")
  jc$request_id <- cops_or_dash(job_row$request_id, "")
  jc$attempt <- as.integer(job_row$attempt %||% 1L)
  jc$parameters <- tryCatch(jsonlite::fromJSON(
    cops_or_dash(job_row$payload_json, "{}"), simplifyVector = FALSE),
    error = function(e) list())
  jc$checkpoint <- tryCatch(jsonlite::fromJSON(
    cops_or_dash(job_row$checkpoint_json, "null"), simplifyVector = FALSE),
    error = function(e) NULL)
  jc$worker_id <- cops_or_dash(job_row$worker_id, "")
  jc$asset_id <- cops_or_dash(job_row$asset_id, "")
  jc$con <- con
  jc$.last_hb <- 0
  jc$progress <- function(done = NULL, total = NULL, stage = NULL,
                          message = "", event_type = "progress",
                          payload = NULL, force = FALSE) {
    now_e <- cops_job_now_epoch()
    cfg <- cops_jobs_cfg()
    if (!force && (now_e - jc$.last_hb) < cfg$heartbeat_sec &&
        is.null(stage) && !nzchar(message)) return(invisible(FALSE))
    jc$.last_hb <- now_e
    fields <- list(updated_at = cops_job_now(),
                   heartbeat_at = cops_job_now(),
                   lease_until = cops_job_ts_after(cfg$lease_sec))
    if (!is.null(done)) fields$progress_done <- as.integer(done)
    if (!is.null(total)) fields$progress_total <- as.integer(total)
    if (!is.null(done) && !is.null(total) && total > 0)
      fields$progress <- min(done / total, 1)
    if (!is.null(stage)) fields$stage <- toupper(stage)
    if (nzchar(message)) fields$message <- cops_job_sanitize(message)
    cops_engine_job_update(con, jc$job_id, fields)
    if (nzchar(message) || !is.null(stage))
      cops_job_event(jc$job_id, event_type = event_type,
                     stage = toupper(cops_or_dash(stage, "")),
                     message = message, payload = payload, con = con)
    invisible(TRUE)
  }
  jc$set_stage <- function(stage, message = "") {
    jc$progress(stage = stage, message = message, force = TRUE)
  }
  jc$checkpoint_save <- function(obj) {
    cops_engine_job_update(con, jc$job_id, list(
      checkpoint_json = as.character(jsonlite::toJSON(
        obj, auto_unbox = TRUE)), updated_at = cops_job_now()))
    invisible(TRUE)
  }
  jc$cancelled <- function() cops_job_cancel_requested(con, jc$job_id)
  jc$emit <- function(event_type, message = "", stage = "",
                      payload = NULL) {
    cops_job_event(jc$job_id, event_type = event_type,
                   stage = toupper(stage), message = message,
                   payload = payload, con = con)
    invisible(TRUE)
  }
  jc
}

#' Execute one claimed job row inside a worker process.  Returns the
#' final state.  Handler errors land as failed/interrupted honestly;
#' retryable failures on resumable types requeue with bounded backoff.
cops_worker_run_job <- function(con, job_row) {
  jid <- as.character(job_row$id)
  jt <- tolower(cops_or_dash(job_row$job_type, job_row$type))
  spec <- cops_job_type(jt)
  if (is.null(spec) || !isTRUE(spec$implemented) ||
      !exists(spec$handler, mode = "function")) {
    cops_engine_job_transition(con, jid, "failed", stage = "FAILED",
      event_type = "failed", message = sprintf("no handler for '%s'", jt),
      fields = list(error_code = "NO_HANDLER"))
    return("failed")
  }
  jc <- cops_job_context(con, job_row)
  t0 <- proc.time()[["elapsed"]]
  # Hard execution budget — a hung handler (dead node socket, stuck
  # subprocess, wedged network call) must fail terminally instead of
  # zombifying the job forever.  setTimeLimit raises an error at the
  # budget, which flows through the normal failure path: retryable
  # timeouts requeue up to max_attempts, then fail — never infinite.
  budget <- as.numeric(Sys.getenv("COPS_JOB_TIMEOUT_SECS", "1800"))
  res <- tryCatch({
    fn <- get(spec$handler, mode = "function")
    setTimeLimit(elapsed = budget, transient = TRUE)
    on.exit(setTimeLimit(elapsed = Inf, transient = TRUE), add = TRUE)
    fn(jc)
  }, error = function(e) e)
  setTimeLimit(elapsed = Inf, transient = TRUE)
  exec_ms <- (proc.time()[["elapsed"]] - t0) * 1000
  if (inherits(res, "error")) {
    msg <- cops_job_sanitize(conditionMessage(res))
    att <- as.integer(job_row$attempt %||% 1L)
    mx <- as.integer(job_row$max_attempts %||% 1L)
    retryable <- isTRUE(spec$resumable) && att < mx &&
      cops_job_retryable_error(msg)
    if (jc$cancelled()) {
      cops_engine_job_transition(con, jid, "cancelled",
        stage = "CANCELLED", event_type = "cancelled",
        message = "cancelled")
      return("cancelled")
    }
    if (retryable) {
      cops_engine_job_transition(con, jid, "queued", stage = "RETRY",
        event_type = "retry",
        message = sprintf("retryable failure — requeued (attempt %d): %s",
                          att + 1L, msg),
        fields = list(attempt = att + 1L,
                      next_attempt_at = cops_job_ts_after(
                        cops_job_backoff_sec(att)),
                      worker_id = "", worker_pid = NA, lease_until = "",
                      heartbeat_at = "", error_code = "RETRY"))
      return("queued")
    }
    cops_engine_job_transition(con, jid, "failed", stage = "FAILED",
      event_type = "failed", message = msg,
      fields = list(error_code = "HANDLER_ERROR"))
    return("failed")
  }
  res <- if (is.list(res)) res else list()
  final <- tolower(cops_or_dash(res$state, "completed"))
  if (!(final %in% c("completed", "completed_with_errors", "failed",
                     "cancelled", "interrupted", "waiting")))
    final <- "completed"
  if (identical(final, "waiting")) {
    # Parent parked on children/external verification — release the
    # lease inside the transition; the rollup or an external reconcile
    # seals it later.  This worker is free for the next claim.
    cops_engine_job_transition(con, jid, "waiting",
      stage = cops_or_dash(res$stage, "VERIFYING"),
      event_type = "waiting",
      message = cops_or_dash(res$message, "awaiting children"),
      fields = list(result_json = cops_job_sanitize(as.character(
        jsonlite::toJSON(res$result %||% list(), auto_unbox = TRUE)))))
    return("waiting")
  }
  if (jc$cancelled() && final %in% c("completed", "completed_with_errors"))
    final <- "cancelled"
  cops_engine_job_transition(con, jid, final,
    stage = toupper(final), event_type = final,
    message = cops_or_dash(res$message, ""),
    payload = res$result,
    fields = list(result_json = cops_job_sanitize(as.character(
      jsonlite::toJSON(res$result %||% list(), auto_unbox = TRUE))),
      error_code = cops_or_dash(res$error_code, "")))
  final
}

#' Worker main loop — claim -> run -> heartbeat; exits after
#' COPS_WORKER_IDLE_SEC with an empty queue.  Also runs the stale-lease
#' reaper + retention on a slow cadence.
cops_worker_main <- function(worker_id = NULL, once = FALSE) {
  con <- cops_job_db()
  worker_id <- cops_or_dash(worker_id,
    sprintf("wrk-%d-%s", Sys.getpid(),
            substr(cops_registry_sha256(paste(Sys.getpid(), Sys.time())),
                   1L, 6L)))
  cfg <- cops_jobs_cfg()
  cops_worker_register(con, worker_id)
  on.exit(cops_worker_deregister(con, worker_id), add = TRUE)
  idle <- 0
  last_reap <- 0
  last_retention <- 0
  repeat {
    now_e <- cops_job_now_epoch()
    if (now_e - last_reap > 15) {
      last_reap <- now_e
      tryCatch(cops_jobs_reap(con), error = function(e)
        cops_swallow_log("job reaper", e))
      tryCatch(cops_workers_reap(con), error = function(e)
        cops_swallow_log("worker reaper", e))
      tryCatch(cops_jobs_refresh_waiting_parents(con),
               error = function(e)
                 cops_swallow_log("job waiting-parent sweep", e))
    }
    if (now_e - last_retention > 3600) {
      last_retention <- now_e
      tryCatch(cops_jobs_retention(con), error = function(e)
        cops_swallow_log("job retention", e))
    }
    jid <- tryCatch(cops_jobs_claim(con, worker_id), error = function(e) NULL)
    if (is.null(jid)) {
      if (isTRUE(once)) break
      idle <- idle + cfg$worker_poll_sec
      cops_worker_heartbeat(con, worker_id)
      if (idle >= cfg$worker_idle_sec) break
      Sys.sleep(cfg$worker_poll_sec)
      next
    }
    idle <- 0
    row <- tryCatch(DBI::dbGetQuery(con,
      "SELECT * FROM jobs WHERE id = ?", list(jid)), error = function(e) NULL)
    if (is.null(row) || !nrow(row)) next
    cops_worker_heartbeat(con, worker_id, job_id = jid)
    tryCatch(cops_worker_run_job(con, as.list(row[1L, , drop = FALSE])),
             error = function(e) {
               tryCatch(cops_engine_job_transition(con, jid, "failed",
                 stage = "FAILED", event_type = "failed",
                 message = conditionMessage(e),
                 fields = list(error_code = "WORKER_ERROR")),
                 error = function(e2)
                   cops_swallow_log("job failed-transition", e2))
             })
    cops_worker_heartbeat(con, worker_id)
    if (isTRUE(once)) break
  }
  invisible(TRUE)
}
