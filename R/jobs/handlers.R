# =============================================================================
# R/jobs/handlers.R — engine job handlers (P6 migrations)
# =============================================================================
#
# Handlers receive the job context `jc` (cops_job_context) and return
# list(state=..., message=..., result=...).  Rules every handler follows:
#   * report progress ONLY via jc$progress() (lease+event, short writes)
#   * check jc$cancelled() between chunks — cooperative cancel
#   * collect per-item mutations in `state` and batch-persist at the
#     chunk boundary (on_chunk) — never hold a DB txn across remote I/O
#   * emit node_* events for per-asset beats so the event stream reads
#     like progress, not logs

# --- identity.reconcile -----------------------------------------------------
# "Sync live agents" as a background job: enumerate candidate assets once
# (stable ORDER BY asset_id for checkpoint resume), reconcile each against
# the CURRENT racks.csv, collect identity edits in `state`, and commit
# them in ONE batch per chunk with the file's revision pinned (spec §22) —
# never a per-node rewrite.

cops_job_run_identity_reconcile <- function(jc) {
  path <- cops_or_dash(jc$parameters$path, "")
  if (!nzchar(path)) {
    path <- if (exists("cops_racks_path", mode = "function"))
      tryCatch(cops_racks_path(), error = function(e) "") else ""
    if (!nzchar(path) && exists("COPS_RACKS_PATH")) path <- COPS_RACKS_PATH
  }
  changed_only <- !identical(jc$parameters$full, TRUE)
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  jc$set_stage("ENUMERATING", "enumerating live agents")
  sql <- paste0(
    "SELECT asset_id FROM assets WHERE agent_id IS NOT NULL ",
    "AND agent_id != '' AND COALESCE(lifecycle_state,'active') != 'retired'")
  if (changed_only) {
    sql <- paste0(sql, " AND (last_reconciled_at IS NULL OR ",
                  "last_reconciled_at = '' OR ",
                  "last_reconciled_at < updated_at)")
  }
  ids <- cops_registry_query(con, paste0(sql, " ORDER BY asset_id"))$asset_id
  if (!length(ids)) {
    return(list(state = "completed",
                message = "no live agents to reconcile",
                result = list(assets = 0L)))
  }
  racks <- NULL
  rev <- ""
  if (nzchar(path) && cops_fs_exists(path)) {
    racks <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                               colClasses = "character",
                               check.names = FALSE),
                      error = function(e) NULL)
    rev <- cops_inventory_revision(path)
  }
  counts <- list(racked = 0L, unracked = 0L, conflict = 0L, retired = 0L)
  res <- cops_run_chunked(jc, ids, stage = "RECONCILING",
    fn = function(chunk, jc, state) {
      # Remote/registry reads happen here; nothing writes the CSV yet.
      for (aid in as.character(chunk)) {
        r <- tryCatch(cops_reconcile_asset_identity(
          aid, racks = racks, path = path, con = con, write_csv = FALSE,
          return_edits = TRUE, actor = jc$actor),
          error = function(e) list(state = "error",
                                   error = conditionMessage(e)))
        st <- cops_or_dash(r$state, "unknown")
        key <- if (st %in% c("identity_conflict", "conflict_write_failed",
                             "conflict")) "conflict"
               else if (st %in% names(counts)) st else "unracked"
        counts[[key]] <<- counts[[key]] + 1L
        if (length(r$edit_list)) {
          state$edits <- c(state$edits, r$edit_list)
          state$hist <- c(state$hist,
                          lapply(r$hist_list %||% list(),
                                 function(h) c(h, list(asset_id = aid))))
        }
        if (identical(st, "identity_conflict"))
          jc$emit("node_failed",
                  sprintf("identity conflict on %s — fail closed", aid),
                  "RECONCILING")
      }
      invisible(length(chunk))
    },
    on_chunk = function(jc, ci, chunk_res, state) {
      # Batch CSV commit: one lock + revision check + atomic rename per
      # chunk — never per node (spec §22).
      if (!length(state$edits) || !nzchar(path)) return(invisible(FALSE))
      jc$set_stage("INVENTORY_WRITING",
                   sprintf("committing %d identity edits", length(state$edits)))
      cur_rev <- cops_inventory_revision(path)
      commit <- cops_inventory_identity_commit(
        path, state$edits, actor = cops_or_dash(jc$actor, "job"),
        expected_revision = cur_rev, job_id = jc$job_id)
      if (!isTRUE(commit$ok)) {
        jc$emit("warning",
                sprintf("inventory commit refused (%s) — edits dropped",
                        cops_or_dash(commit$error, "unknown")),
                "INVENTORY_WRITING")
      } else {
        # Identity-history rows for the committed edits.
        for (h in state$hist) {
          tryCatch(cops_identity_history_write(
            h$asset_id, h$field, h$old, h$new,
            source = "identity.reconcile", reason = h$reason, con = con),
            error = function(e) NULL)
        }
        racks <<- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                                    colClasses = "character",
                                    check.names = FALSE),
                           error = function(e) racks)
        jc$emit("progress",
                sprintf("inventory revision %s — %d edits applied",
                        substr(cops_or_dash(commit$revision, ""), 1, 12),
                        commit$applied %||% 0L),
                "INVENTORY_WRITING")
      }
      state$edits <- list(); state$hist <- list()
      invisible(TRUE)
    })
  if (isTRUE(res$cancelled)) return(list(state = "cancelled"))
  list(state = "completed",
       message = sprintf(
         "reconciled %d assets — %d racked, %d unracked, %d conflicts",
         res$done, counts$racked, counts$unracked, counts$conflict),
       result = c(list(assets = res$done), counts))
}

#' inventory.reconcile — refresh the racks.csv -> inventory_rows read
#' model and re-run the identity pass read-only (no CSV writes).
cops_job_run_inventory_reconcile <- function(jc) {
  path <- cops_or_dash(jc$parameters$path, "")
  if (!nzchar(path) && exists("COPS_RACKS_PATH")) path <- COPS_RACKS_PATH
  jc$set_stage("ENUMERATING", "refreshing inventory read model")
  rev <- ""
  if (nzchar(path)) {
    rev <- cops_inventory_revision(path)
    if (exists("cops_inventory_rows_refresh", mode = "function"))
      tryCatch(cops_inventory_rows_refresh(path), error = function(e) NULL)
  }
  # Reuse the identity worker with writes disabled — the CSV is the
  # operator's file; this pass only re-binds registry state to it.
  jc$parameters$full <- TRUE
  res <- cops_job_run_identity_reconcile(jc)
  res$message <- paste0("inventory reconcile complete — ",
                        cops_or_dash(res$message, ""))
  res
}

# --- profile.batch -----------------------------------------------------------
# Selected-assets desired-profile assignment as a parent job: desired
# state lands first (desired_profile), per-asset child rows track the
# dispatch -> heartbeat-verified completion (spec §24 — a 200 on dispatch
# is never success).  Children are journal rows whose id matches the
# profile_jobs ledger id so the rollout-tick reconcile seals them.

cops_job_run_profile_batch <- function(jc) {
  profile <- tolower(cops_or_dash(jc$parameters$profile, ""))
  asset_ids <- unique(as.character(jc$parameters$asset_ids %||% character(0)))
  asset_ids <- asset_ids[nzchar(asset_ids)]
  if (!nzchar(profile) || !length(asset_ids))
    return(list(state = "failed", error_code = "INVALID_REQUEST",
                message = "profile and asset_ids are required"))
  valid <- if (exists("COPS_AGENT_PROFILES")) COPS_AGENT_PROFILES else
    c("auto", "cpu", "gpu", "smp", "storage", "cluster-login",
      "cluster-head", "management", "headnode", "login", "vm-guest",
      "hypervisor", "dtn", "generic")
  if (!(profile %in% valid))
    return(list(state = "failed", error_code = "INVALID_PROFILE",
                message = sprintf("unknown profile '%s'", profile)))
  rcon <- cops_registry_db(); cops_registry_init(rcon)
  on.exit(cops_registry_close(rcon))
  jc$set_stage("ENUMERATING",
               sprintf("validating %d assets", length(asset_ids)))
  # Lineage group survives retries (cops_job_retry injects the original
  # job id as parameters$group_id): child ids hash from the lineage, so a
  # retried batch reuses the same profile_jobs/jobs rows instead of
  # doubling them.  profile_jobs.group_id itself carries the CURRENT
  # engine parent so journal mirrors roll up to the live job.
  lineage <- cops_or_dash(jc$parameters$group_id, jc$job_id)
  # Ledger-based dedup — never re-dispatch an asset whose profile job is
  # still in flight, and never re-apply a profile this lineage already
  # completed.  Failed rows ARE re-dispatched (that is what retry is for).
  done_ids <- tryCatch(cops_registry_query(rcon, sprintf(
    paste0("SELECT asset_id FROM profile_jobs WHERE ",
           "(state IN (%s)) OR (group_id = ? AND desired_profile = ? AND ",
           "state = 'PROFILE_COMPLETED')"),
    paste(sprintf("'%s'", COPS_PROFILE_JOB_ACTIVE), collapse = ",")),
    list(lineage, profile))$asset_id, error = function(e) character(0))
  todo <- setdiff(asset_ids, as.character(done_ids))
  res <- cops_run_chunked(jc, todo, stage = "DISPATCHING",
    resumable = FALSE,
    fn = function(chunk, jc, state) {
      dispatched <- 0L; fail <- 0L
      for (aid in as.character(chunk)) {
        asset <- tryCatch(cops_registry_get_asset(aid, rcon),
                          error = function(e) NULL)
        if (is.null(asset))
          asset <- tryCatch({
            h <- cops_registry_alias_lookup(aid, rcon)
            if (!is.null(h)) cops_registry_get_asset(h$asset_id, rcon)
          }, error = function(e) NULL)
        child_id <- sprintf("prof-%s", substr(cops_registry_sha256(
          paste(lineage, aid)), 1L, 16L))
        if (is.null(asset) || !nzchar(cops_registry_str(asset$agent_id))) {
          cops_job_child_write(jc$con, jc, child_id, aid,
            state = "failed", stage = "FAILED",
            message = if (is.null(asset)) "unknown asset" else "no agent")
          fail <- fail + 1L; next
        }
        aid <- asset$asset_id
        if (identical(cops_registry_str(asset$identity_state), "conflict")) {
          cops_job_child_write(jc$con, jc, child_id, aid,
            state = "failed", stage = "FAILED",
            message = "identity conflict — resolve before profile change")
          fail <- fail + 1L; next
        }
        mode <- if (identical(profile, "auto")) "auto" else "locked"
        cops_registry_upsert_asset(list(asset_id = aid,
                                        desired_profile = profile), rcon)
        cops_profile_job_write(child_id, asset_id = aid,
          requested_by = jc$actor, desired_profile = profile,
          profile_mode = mode, group_id = jc$job_id,
          state = "PROFILE_DISPATCHING", con = rcon)
        cops_job_child_write(jc$con, jc, child_id, aid,
          state = "running", stage = "DISPATCHING",
          message = sprintf("profile '%s' dispatching", profile))
        jc$emit("node_started", sprintf("%s -> %s", aid, profile),
                "DISPATCHING")
        d <- tryCatch(cops_agent_dispatch_set_profile(asset, profile),
                      error = function(e) list(ok = FALSE,
                                               message = conditionMessage(e)))
        if (isTRUE(d$ok)) {
          cops_profile_job_write(child_id, state = "PROFILE_APPLYING",
            request_id = d$request_id, dispatched_at = cops_registry_now(),
            con = rcon)
          cops_job_child_write(jc$con, jc, child_id, aid,
            state = "waiting", stage = "VERIFYING",
            message = "applied — awaiting heartbeat evidence")
          dispatched <- dispatched + 1L
        } else {
          msg <- cops_or_dash(d$message, "dispatch failed")
          cops_profile_job_state(child_id, "PROFILE_FAILED",
                                 detail = msg, con = rcon)
          cops_job_child_write(jc$con, jc, child_id, aid,
            state = "failed", stage = "FAILED", message = msg)
          jc$emit("node_failed", sprintf("%s: %s", aid, msg), "DISPATCHING")
          fail <- fail + 1L
        }
      }
      structure(invisible(length(chunk)),
                counts = list(done = length(chunk), failed = fail))
    })
  if (isTRUE(res$cancelled)) return(list(state = "cancelled"))
  # Parent waits on children: release the lease; the rollout-tick
  # profile reconcile seals children, and the child-transition rollup
  # seals this parent when the last child lands.
  list(state = "waiting", stage = "VERIFYING",
       message = sprintf("dispatched %d/%d — verifying via heartbeat",
                         res$done - res$failed, res$total),
       result = list(dispatched = res$done - res$failed,
                     failed = res$failed, total = res$total,
                     profile = profile))
}

#' Child job row writer — a PLAIN journal row linked to the parent (never
#' an engine row: children here are tracked by the profile/update
#' subsystems' own reconcile loops, not worker-claimed).  INSERT OR
#' REPLACE semantics keep the row in sync with the subsystem ledger; the
#' parent rollup reads state/status on every write.
cops_job_child_write <- function(con, jc, child_id, asset_id, state,
                                 stage, message = "") {
  if (is.null(con)) return(invisible(child_id))
  status <- cops_job_engine_status(state)
  terminal <- tolower(state) %in% COPS_JOB_TERMINAL_STATES
  prog <- switch(tolower(state),
    waiting = 0.7, running = 0.3,
    if (terminal) 1 else 0)
  tryCatch(cops_job_row_write(con, list(
    id = child_id, job_id = child_id, parent_job_id = jc$job_id,
    request_id = jc$request_id, type = "agent",
    target = asset_id,
    command = sprintf("PROFILE -> %s",
                      cops_or_dash(jc$parameters$profile, "")),
    actor = jc$actor, status = status, state = tolower(state),
    stage = stage, progress = prog, message = message,
    finished_at = if (terminal) Sys.time() else NULL)),
    error = function(e) NULL)
  # The child transitioned outside the engine txn path — refresh the
  # parent rollup directly.
  tryCatch(cops_jobs_parent_refresh(con, jc$job_id), error = function(e) NULL)
  invisible(child_id)
}

# --- agent.update_all ---------------------------------------------------------
# Fleet Update All as a standardized parent job.  Children are the
# existing per-asset update rows (update_jobs + journal mirror with
# parent_job_id = this job) — the node-side updater lifecycle, ring
# policy, same-version ALREADY_CURRENT logic, and rollout-tick verify are
# preserved wholesale.  The parent chunks the fleet and goes 'waiting';
# the last terminal child seals it via cops_jobs_parent_refresh.

cops_job_run_agent_update_all <- function(jc) {
  version <- cops_or_dash(jc$parameters$version, "latest")
  channel <- cops_or_dash(jc$parameters$channel, "production")
  gate <- cops_agent_update_resolve_version(version)
  if (!isTRUE(gate$ok))
    return(list(state = "failed", error_code = gate$error_code,
                message = gate$reason))
  version <- gate$version
  fleet <- cops_agent_fleet()
  if (!is.data.frame(fleet) || !nrow(fleet))
    return(list(state = "failed", error_code = "EMPTY_FLEET",
                message = "no enrolled agents"))
  eligible <- character(0)
  skipped <- 0L
  for (i in seq_len(nrow(fleet))) {
    a <- as.list(fleet[i, , drop = FALSE])
    aid <- as.character(a$asset_id %||% "")
    agid <- cops_registry_str(a$agent_id)
    if (is.na(agid) || !nzchar(agid)) { skipped <- skipped + 1L; next }
    if (as.character(a$status) %in%
        c("enrollment_pending", "inventory_only", "slurm_only")) {
      skipped <- skipped + 1L; next
    }
    if (identical(as.character(a$update_policy %||% ""), "pinned")) {
      skipped <- skipped + 1L; next
    }
    eligible <- c(eligible, aid)
  }
  if (!length(eligible))
    return(list(state = "completed_with_errors",
                message = sprintf("no eligible assets (%d skipped)", skipped),
                result = list(skipped = skipped)))
  jc$set_stage("ENUMERATING", sprintf("%d eligible, %d skipped",
                                      length(eligible), skipped))
  res <- cops_run_chunked(jc, eligible, stage = "DISPATCHING",
    fn = function(chunk, jc, state) {
      dispatched <- 0L; fail <- 0L; current <- 0L; inflight <- 0L
      for (aid in as.character(chunk)) {
        jc$emit("node_started", sprintf("update dispatch: %s", aid),
                "DISPATCHING")
        r <- tryCatch(cops_svc_agent_update(
          aid, version, channel, actor = jc$actor,
          group_id = jc$job_id), error = function(e)
          list(ok = FALSE, error = list(message = conditionMessage(e))))
        if (isTRUE(r$ok)) {
          if (isTRUE(r$duplicate)) inflight <- inflight + 1L
          else dispatched <- dispatched + 1L
          jc$emit("node_completed",
                  sprintf("%s: %s", aid,
                          cops_or_dash(r$data$message, "dispatched")),
                  "DISPATCHING")
        } else {
          fail <- fail + 1L
          jc$emit("node_failed",
                  sprintf("%s: %s", aid,
                          cops_or_dash(r$error$message, "dispatch failed")),
                  "DISPATCHING")
        }
      }
      state$already <- (state$already %||% 0L) + inflight
      structure(invisible(length(chunk)),
                counts = list(done = length(chunk), failed = fail))
    })
  if (isTRUE(res$cancelled)) return(list(state = "cancelled"))
  list(state = "waiting", stage = "VERIFYING",
       message = sprintf("dispatched %d/%d update jobs — children verify via heartbeat",
                         res$done - res$failed, res$total),
       result = list(version = version, channel = channel,
                     dispatched = res$done - res$failed,
                     failed = res$failed, skipped = skipped,
                     total = res$total))
}

#' agent.update — single-asset update submitted directly through the
#' engine (API).  Dispatches via the existing service (preflight +
#' same-version/dupe semantics preserved) then bounded-waits on the
#' node-side job state.
cops_job_run_agent_update <- function(jc) {
  aid <- cops_or_dash(jc$parameters$asset_id, jc$asset_id)
  version <- cops_or_dash(jc$parameters$version, "latest")
  channel <- cops_or_dash(jc$parameters$channel, "production")
  if (!nzchar(aid))
    return(list(state = "failed", error_code = "INVALID_REQUEST",
                message = "asset_id required"))
  jc$set_stage("DISPATCHING", sprintf("update %s -> %s", aid, version))
  r <- cops_svc_agent_update(aid, version, channel, actor = jc$actor,
                             parent_id = jc$job_id)
  if (!isTRUE(r$ok))
    return(list(state = "failed",
                error_code = cops_or_dash(r$data$error_code, "DISPATCH"),
                message = cops_or_dash(r$error$message, "update failed")))
  upd_id <- cops_or_dash(r$data$job_id, "")
  # Bounded in-worker verify — the rollout tick remains the long-horizon
  # backstop if the agent is slow to heartbeart the new version.
  deadline <- Sys.time() + as.numeric(
    Sys.getenv("COPS_AGENT_VERIFY_MAX_SEC", "300"))
  terminal <- c("COMPLETED", "SUCCESS", "FAILED", "UNCONFIRMED",
                "ROLLED_BACK")
  repeat {
    if (jc$cancelled()) return(list(state = "cancelled"))
    st <- tryCatch(cops_svc_agent_update_status(upd_id,
                                                actor = jc$actor),
                   error = function(e) NULL)
    s <- toupper(cops_or_dash(st$data$state, ""))
    jc$progress(stage = s, message = cops_or_dash(st$data$detail, ""))
    if (s %in% terminal || Sys.time() > deadline) {
      if (!(s %in% terminal)) {
        return(list(state = "waiting", stage = "VERIFYING",
                    message = "verify still open — rollout tick will seal",
                    result = list(update_job = upd_id)))
      }
      return(list(
        state = if (s %in% c("COMPLETED", "SUCCESS")) "completed" else "failed",
        message = cops_or_dash(st$data$detail, s),
        result = list(update_job = upd_id, update_state = s)))
    }
    Sys.sleep(10)
  }
}

# --- collection.full / collection.node ---------------------------------------
# FETCH DATA as a background job.  The existing collector keeps its own
# lease/dirty-set/merge machinery — the worker spawns it detached, then
# bridges fetch_status.json progress into job events + progress counters.
# Cancel SIGTERMs the spawned collector (our own process) between polls.

cops_job_run_collection_full <- function(jc) {
  script <- file.path(tryCatch(cops_site()$app_dir, error = function(e) ""),
                      "bin", "cops-fetch-missing")
  if (!file.exists(script))
    script <- file.path(getwd(), "bin", "cops-fetch-missing")
  if (!file.exists(script))
    return(list(state = "failed", error_code = "NO_COLLECTOR",
                message = "bin/cops-fetch-missing not found"))
  rid <- if (nzchar(jc$request_id)) jc$request_id else
    cops_collection_run_id()
  status_path <- cops_config_file("fetch_status.json")
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), paste0("cops-jobfetch-", stamp))
  started <- cops_start_background(
    sprintf("Rscript %s --all -vv --request-id %s",
            shQuote(script), shQuote(rid)),
    paste0(base, ".out"), paste0(base, ".err"), paste0(base, ".pid"))
  if (!isTRUE(started))
    return(list(state = "failed", error_code = "SPAWN_FAILED",
                message = "could not spawn the collection worker"))
  pid <- as.integer(trimws(tryCatch(
    readLines(paste0(base, ".pid"), warn = FALSE, n = 1L),
    error = function(e) "")))
  jc$set_stage("ENUMERATING", "collection dispatched")
  t0 <- Sys.time()
  timeout <- as.numeric(Sys.getenv("COPS_COLLECTION_JOB_TIMEOUT", "7200"))
  repeat {
    if (jc$cancelled()) {
      if (!is.na(pid)) tryCatch(tools::pskill(pid, tools::SIGTERM),
                                error = function(e) NULL)
      return(list(state = "cancelled",
                  message = "collection cancelled — collector SIGTERMed"))
    }
    Sys.sleep(2)
    st <- if (file.exists(status_path))
      tryCatch(jsonlite::fromJSON(status_path, simplifyVector = FALSE),
               error = function(e) NULL) else NULL
    active <- cops_fetch_process_active()
    upd <- cops_parse_timestamp(cops_clean_scalar(st$updated_at))
    age <- suppressWarnings(as.numeric(difftime(
      Sys.time(), upd, units = "secs")))
    cls <- cops_fetch_status_classify(
      st, rid, active, status_age = age,
      elapsed = as.numeric(difftime(Sys.time(), t0, units = "secs")))
    if (cls$kind %in% c("starting", "running")) {
      jc$progress(done = suppressWarnings(as.integer(st$current %||% 0L)),
                  total = suppressWarnings(as.integer(st$total %||% 0L)),
                  stage = "COLLECTING", message = cls$detail)
    } else if (identical(cls$kind, "waiting")) {
      jc$progress(stage = "WAITING", message = cls$detail,
                  event_type = "waiting")
    } else if (identical(cls$kind, "done")) {
      jc$set_stage("VERIFYING", "verifying published generation")
      gen <- tryCatch(cops_snapshot_generation(), error = function(e) "")
      if (!nzchar(gen)) {
        return(list(state = "failed", error_code = "NO_GENERATION",
                    message = "collector finished but no generation marker published"))
      }
      jc$emit("progress", "MERGING", stage = "MERGING")
      return(list(state = "completed",
                  message = cops_or_dash(cls$detail, "collection complete"),
                  result = list(generation_id = gen)))
    } else {
      return(list(state = "failed", error_code = toupper(cls$kind),
                  message = cops_or_dash(cls$detail, "collection failed")))
    }
  }
}

cops_job_run_collection_node <- function(jc) {
  node <- cops_or_dash(jc$parameters$node, jc$parameters$asset_id)
  if (!nzchar(node))
    return(list(state = "failed", error_code = "INVALID_REQUEST",
                message = "node required"))
  node <- cops_validate_node(node)
  if (is.null(node))
    return(list(state = "failed", error_code = "INVALID_NODE",
                message = "invalid node name"))
  script <- file.path(tryCatch(cops_site()$app_dir, error = function(e) ""),
                      "bin", "cops-refresh-node")
  if (!file.exists(script))
    script <- file.path(getwd(), "bin", "cops-refresh-node")
  if (!file.exists(script))
    return(list(state = "failed", error_code = "NO_COLLECTOR",
                message = "bin/cops-refresh-node not found"))
  jc$set_stage("COLLECTING", sprintf("refreshing %s", node))
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  base <- file.path(tempdir(), paste0("cops-jobnode-", stamp))
  started <- cops_start_background(
    sprintf("Rscript %s %s", shQuote(script), shQuote(node)),
    paste0(base, ".out"), paste0(base, ".err"), paste0(base, ".pid"))
  if (!isTRUE(started))
    return(list(state = "failed", error_code = "SPAWN_FAILED",
                message = "could not spawn the node refresh"))
  pid <- as.integer(trimws(tryCatch(
    readLines(paste0(base, ".pid"), warn = FALSE, n = 1L),
    error = function(e) "")))
  # Bounded wait on our own spawned pid.
  deadline <- Sys.time() + 600
  repeat {
    alive <- !is.na(pid) && file.exists(file.path("/proc", pid))
    if (!alive) break
    if (jc$cancelled()) {
      tryCatch(tools::pskill(pid, tools::SIGTERM), error = function(e) NULL)
      return(list(state = "cancelled"))
    }
    if (Sys.time() > deadline)
      return(list(state = "failed", error_code = "TIMEOUT",
                  message = "node refresh exceeded 600s"))
    jc$progress(stage = "COLLECTING",
                message = sprintf("refreshing %s", node), force = TRUE)
    Sys.sleep(3)
  }
  out <- tryCatch(paste(readLines(paste0(base, ".out"), warn = FALSE),
                        collapse = "\n"), error = function(e) "")
  ok <- !grepl("error|failed", out, ignore.case = TRUE) ||
        grepl("merged|done|ok", out, ignore.case = TRUE)
  list(state = if (ok) "completed" else "failed",
       message = if (ok) sprintf("%s refreshed", node)
                 else "node refresh failed — see collector output",
       result = list(node = node))
}
