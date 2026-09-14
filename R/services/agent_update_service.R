# R/services/agent_update_service.R — API-driven agent updates.
#
# Manual and automatic updates converge on ONE engine:
#   update job (registry) -> POST /api/update-agent on cops-updater :3837
#   (transition agents still answer the agent :3835 action endpoint, which
#   proxies the same fixed operation)
#   -> staged transient systemd unit (pip install --upgrade cops-agent +
#      service restart, survives the updater/agent restart it performs)
#   -> verify: heartbeat carrying the desired version, or agent API
#      version+health when reachable.
#
# pip is never run by the management host and the package name is never a
# remote parameter — the updater owns the fixed operation.  Success
# requires reconnection + expected version + health — a zero pip exit
# code alone is never final success.  Jobs never time out while a
# heartbeat can still prove the outcome; a silent agent waits to the
# offline threshold before UNCONFIRMED.

AGENT_UPDATE_STATES <- c("QUEUED", "DISPATCHED", "ACCEPTED", "DOWNLOADING",
                         "INSTALLING", "RESTARTING", "VERIFYING", "SUCCESS",
                         "FAILED", "UNCONFIRMED", "ROLLED_BACK")

#' TRUE when the operator explicitly re-enabled the legacy SSH install
#' fallback (COPS_AGENT_UPDATE_SSH_FALLBACK=1).  Default OFF: a failed
#' updater-API dispatch settles the job FAILED/UNCONFIRMED with the
#' dispatch diagnostic — SSH only ever runs as a separately invoked
#' operator recovery action (agent-update-manual).
cops_agent_update_ssh_fallback_enabled <- function() {
  identical(as.character(
    tryCatch(cops_site()$agent_update_ssh_fallback,
             error = function(e) "") %||% ""), "1")
}

#' Create + dispatch an update job for an asset.
cops_svc_agent_update <- function(asset_id, desired_version = "latest",
                                  channel = "production", actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return(cops_error("not_found", "unknown asset"))
  # Idempotency: an identical update already in flight returns that job
  # instead of forking a duplicate (operation lock = type+asset+version).
  existing <- tryCatch(cops_agent_update_active_job(
    asset_id, desired_version), error = function(e) NULL)
  if (!is.null(existing)) {
    return(list(ok = TRUE, duplicate = TRUE, data = list(
      job_id = existing$job_id, asset_id = asset_id,
      state = as.character(existing$state), request_id = existing$job_id,
      message = "Already running")))
  }
  job_id <- cops_agent_update_job_create(asset_id, actor,
                                         desired_version, channel)
  dispatch <- cops_agent_dispatch_update(asset, job_id, desired_version,
                                         channel)
  if (!isTRUE(dispatch$ok)) {
    # API dispatch failed (stale agent, TLS mismatch, unreachable).
    # Default policy: settle FAILED with the dispatch diagnostic — no SSH.
    # The manual installer only runs when the operator explicitly re-enabled
    # COPS_AGENT_UPDATE_SSH_FALLBACK=1 or invokes agent-update-manual.
    launched <- cops_agent_update_ssh_fallback_enabled() && isTRUE(tryCatch(
      cops_agent_update_manual_start(asset, job_id, desired_version),
      error = function(e) FALSE))
    if (isTRUE(launched)) {
      con <- cops_registry_db(); cops_registry_init(con)
      cops_registry_exec(con,
        "UPDATE update_jobs SET channel = 'manual' WHERE job_id = ?",
        list(job_id))
      cops_agent_update_job_state(job_id, "DISPATCHED",
        sprintf("api unreachable (%s); manual ssh update in progress",
                cops_or_dash(dispatch$message, "dispatch failed")),
        con = con)
      cops_registry_close(con)
      return(list(ok = TRUE, data = list(
        job_id = job_id, asset_id = asset_id, state = "DISPATCHED",
        request_id = job_id, path = "manual")))
    }
    msg <- if (cops_agent_update_ssh_fallback_enabled()) {
      sprintf("%s (manual SSH fallback failed to launch)",
              cops_or_dash(dispatch$message, "dispatch failed"))
    } else {
      sprintf(paste0("%s (automatic SSH fallback disabled; run ",
                     "agent-update-manual for operator recovery)"),
              cops_or_dash(dispatch$message, "dispatch failed"))
    }
    cops_agent_update_job_state(job_id, "FAILED", msg)
    return(cops_error("backend_unreachable", msg))
  }
  cops_agent_update_job_state(job_id, "DISPATCHED",
                              dispatch$request_id %||% "")
  list(ok = TRUE, data = list(job_id = job_id, asset_id = asset_id,
                              state = "DISPATCHED",
                              request_id = dispatch$request_id))
}

#' Dispatch an update job to EVERY enrolled agent (fleet-wide "Update All").
#' Skips enrollment-pending rows, pinned assets, and assets without an
#' agent route.  Returns per-asset job ids + failure list.
cops_svc_agent_update_all <- function(desired_version = "latest",
                                      channel = "production", actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  fleet <- cops_agent_fleet()
  if (!is.data.frame(fleet) || !nrow(fleet)) {
    return(cops_error("not_found", "no enrolled agents"))
  }
  dispatched <- character(0)
  failed <- list()
  for (i in seq_len(nrow(fleet))) {
    a <- as.list(fleet[i, , drop = FALSE])
    aid <- as.character(a$asset_id %||% "")
    # nzchar(NA) is TRUE — agentless stubs (inventory_only/slurm_only rows
    # with NA agent_id) must not produce doomed "no agent route" jobs.
    agid <- cops_registry_str(a$agent_id)
    if (is.na(agid) || !nzchar(agid)) next
    if (as.character(a$status) %in%
        c("enrollment_pending", "inventory_only", "slurm_only")) next
    if (identical(as.character(a$update_policy %||% ""), "pinned")) next
    job_id <- cops_agent_update_job_create(aid, actor,
                                           desired_version, channel)
    d <- cops_agent_dispatch_update(a, job_id, desired_version, channel)
    if (isTRUE(d$ok)) {
      cops_agent_update_job_state(job_id, "DISPATCHED",
                                  d$request_id %||% "")
      dispatched <- c(dispatched, job_id)
    } else {
      # Same policy as the single-asset path: a failed API dispatch settles
      # FAILED with the diagnostic.  Update All must never silently SSH —
      # the manual installer runs only under the explicit fallback gate.
      launched <- cops_agent_update_ssh_fallback_enabled() &&
        isTRUE(tryCatch(
          cops_agent_update_manual_start(a, job_id, desired_version),
          error = function(e) FALSE))
      if (isTRUE(launched)) {
        con2 <- cops_registry_db(); cops_registry_init(con2)
        cops_registry_exec(con2,
          "UPDATE update_jobs SET channel = 'manual' WHERE job_id = ?",
          list(job_id))
        cops_registry_close(con2)
        cops_agent_update_job_state(job_id, "DISPATCHED",
          sprintf("api unreachable (%s); manual ssh update in progress",
                  cops_or_dash(d$message, "dispatch failed")))
      } else {
        cops_agent_update_job_state(job_id, "FAILED",
          sprintf("%s (automatic SSH fallback disabled)",
                  cops_or_dash(d$message, "dispatch failed")))
      }
      failed[[aid]] <- d$message %||% "dispatch failed"
    }
  }
  list(ok = TRUE, data = list(
    desired_version = desired_version, channel = channel,
    dispatched = length(dispatched), job_ids = dispatched,
    failed = failed))
}

#' GET an agent endpoint trying every route candidate in turn — a name the
#' agent cert does not cover (TLS verify failure), a stale DNS entry, or a
#' dead interface on one candidate must not sink the call while another
#' registered route still works.  Returns the first response curl could
#' parse (ok TRUE or an API-level error body); the last transport failure
#' when nothing answered.
cops_agent_get_first <- function(asset, path, timeout = 8L, query = "",
                                 port = NULL) {
  tls <- cops_agent_tls(asset)
  urls <- cops_agent_url_candidates(asset, path, port = port)
  last <- list(ok = FALSE, output = "no agent route")
  for (url in urls) {
    u <- if (nzchar(query)) sprintf("%s?%s", url, query) else url
    res <- cops_curl_get_json(u, token = cops_exporter_token(),
                              timeout = timeout, ca = tls$ca,
                              cert = tls$cert, key = tls$key)
    if (isTRUE(res$ok) || is.list(res$output)) return(res)
    last <- res
  }
  last
}

#' Fetch a job record — cops-updater /api/job-status first (pip fleet),
#' then the agent's action-status (transition agents still proxying to
#' the old broker).  Same record shape either way.
cops_updater_job_status <- function(asset, request_id, timeout = 8L) {
  q <- sprintf("request_id=%s",
               utils::URLencode(as.character(request_id)))
  res <- cops_agent_get_first(asset, "/api/job-status", timeout = timeout,
                              query = q, port = cops_updater_port())
  if (!isTRUE(res$ok)) {
    res <- cops_agent_get_first(asset, "/api/v1/agent/action-status",
                                timeout = timeout, query = q)
  }
  res
}

#' POST the update action to the cops-updater API (:3837) over the node's
#' registered routes.  The body carries everything the staged pip install
#' needs — a short-TTL repo key and the canonical edge URL — so the update
#' is reproducible even on nodes whose pip-repo.conf/repo.key are missing
#' or whose agent.yml still holds a stale server.  Nodes without a running
#' updater (the RPM fleet) fail dispatch fast and take the manual
#' install.sh --migrate path instead of a dead dnf transaction.
cops_agent_dispatch_update <- function(asset, job_id, desired_version,
                                       channel) {
  urls <- cops_agent_url_candidates(asset, "/api/update-agent",
                                    port = cops_updater_port())
  if (!length(urls)) {
    return(list(ok = FALSE, message = "no agent route"))
  }
  # A fresh short-TTL repo key rides inside the request — the updater
  # stages it for the pip download, so the package fetch always has a
  # credential even when the node's on-disk key is absent or revoked.
  repo_key <- tryCatch(
    cops_repo_key_create(note = sprintf("update %s", job_id),
                         created_by = "agent-update",
                         ttl_sec = 3600L)$key,
    error = function(e) "")
  body <- jsonlite::toJSON(list(
    operation = "agent.update",
    request_id = job_id,
    target = asset$agent_id %||% asset$asset_id,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 300,
    desired_version = desired_version,
    channel = channel,
    server = cops_or_dash(tryCatch(cops_mgmt_edge(),
                                   error = function(e) ""), ""),
    repo_key = repo_key), auto_unbox = TRUE)
  tls <- cops_agent_tls(asset)
  last_msg <- "agent refused update"
  for (url in urls) {
    res <- cops_curl_post_json(url, cops_exporter_token(),
                               as.character(body), raw = TRUE,
                               ca = tls$ca, cert = tls$cert, key = tls$key)
    data <- if (is.list(res$output)) res$output$data %||% list() else list()
    if (isTRUE(res$ok) && isTRUE(data$accepted)) {
      return(list(ok = TRUE, request_id = data$request_id %||% job_id,
                  message = "", route = url))
    }
    last_msg <- if (is.list(res$output)) {
      cops_or_dash(res$output$error$message %||% res$output$message,
                   "agent refused update")
    } else {
      # Transport failure — curl's own error line (e.g. status 51 cert
      # verify, status 7 refused, status 28 timeout).
      cops_or_dash(as.character(res$output)[1], "transport failure")
    }
  }
  list(ok = FALSE, message = last_msg)
}

#' Remotely change an agent's profile: POST /api/agent/set-profile
#' on cops-updater -> `cops-agent setup <profile>` + agent restart.  The profile is
#' validated against the agent-side allowlist; 'auto' re-resolves at the
#' agent on restart.
cops_svc_agent_set_profile <- function(asset_id, profile, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.manage %||%
                             "agent.manage")) {
    return(cops_error("forbidden", "Permission denied: agent.manage"))
  }
  profile <- tolower(cops_or_dash(profile, ""))
  if (!nzchar(profile)) {
    return(cops_error("invalid_request", "profile required"))
  }
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset) || !nzchar(cops_registry_str(asset$agent_id))) {
    # allow lookup by name too
    hit <- cops_registry_alias_lookup(asset_id)
    if (!is.null(hit)) asset <- cops_registry_get_asset(hit$asset_id)
  }
  if (is.null(asset)) {
    return(cops_error("not_found", "no such asset/agent"))
  }
  d <- cops_agent_dispatch_set_profile(asset, profile)
  if (!isTRUE(d$ok)) {
    return(cops_error("command_failed", d$message))
  }
  cops_registry_upsert_asset(list(asset_id = asset$asset_id,
                                  profile = profile))
  list(ok = TRUE, data = list(asset_id = asset$asset_id,
                              agent_id = asset$agent_id,
                              profile = profile,
                              request_id = d$request_id))
}

cops_agent_dispatch_set_profile <- function(asset, profile) {
  urls <- c(
    cops_agent_url_candidates(asset, "/api/agent/set-profile",
                              port = cops_updater_port()),
    cops_agent_url_candidates(asset,
                              "/api/v1/agent/actions/set-profile"))
  if (!length(urls)) {
    return(list(ok = FALSE, message = "no agent route"))
  }
  job_id <- sprintf("setprof-%s-%d",
                    substr(cops_registry_sha256(paste0(asset$asset_id,
                                                       Sys.time())), 1, 8),
                    as.integer(Sys.time()))
  body <- jsonlite::toJSON(list(
    operation = "agent.set_profile",
    request_id = job_id,
    target = asset$agent_id %||% asset$asset_id,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 300,
    profile = profile), auto_unbox = TRUE)
  tls <- cops_agent_tls(asset)
  res <- list(ok = FALSE, output = NULL)
  for (url in urls) {
    res <- cops_curl_post_json(url, cops_exporter_token(),
                               as.character(body), raw = TRUE,
                               ca = tls$ca, cert = tls$cert, key = tls$key)
    if (isTRUE(res$ok) || is.list(res$output)) break
  }
  data <- res$output$data %||% list()
  if (!isTRUE(res$ok) || !isTRUE(data$accepted)) {
    msg <- cops_or_dash(res$output$error$message %||% res$output$message,
                        "agent refused set-profile")
    return(list(ok = FALSE, message = msg))
  }
  list(ok = TRUE, request_id = data$request_id %||% job_id, message = "")
}

#' Verify an update job: reconnect + expected version + health + snapshot.
#'
#' Returns the terminal lifecycle state.  A disappeared agent is
#' UNCONFIRMED, never SUCCESS.
cops_agent_verify_update <- function(asset_id, job_id,
                                     expected_version = NULL,
                                     max_wait_s = 300L,
                                     poll_s = 10L) {
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return("FAILED")
  if (!length(cops_agent_route_candidates(asset))) {
    cops_agent_update_job_state(job_id, "FAILED", "no agent route")
    return("FAILED")
  }
  deadline <- Sys.time() + max_wait_s
  cops_agent_update_job_state(job_id, "VERIFYING")
  while (Sys.time() < deadline) {
    ver <- cops_agent_get_first(asset, "/api/v1/agent/version",
                                timeout = 10L)
    if (isTRUE(ver$ok)) {
      health <- cops_agent_get_first(asset, "/api/v1/agent/health",
                                     timeout = 10L)
      healthy <- isTRUE(health$ok) &&
        identical(health$output$status %||% "", "ok")
      version_ok <- is.null(expected_version) ||
        identical(as.character(ver$output$version %||% ""),
                  as.character(expected_version))
      if (healthy && version_ok) {
        cops_agent_update_job_state(job_id, "SUCCESS",
          sprintf("version=%s health=ok",
                  as.character(ver$output$version %||% "?")))
        cops_registry_upsert_asset(list(
          asset_id = asset_id,
          installed_version = cops_registry_str(ver$output$version)))
        return("SUCCESS")
      }
    }
    Sys.sleep(poll_s)
  }
  cops_agent_update_job_state(job_id, "UNCONFIRMED",
    "agent did not reconnect with expected version/health")
  "UNCONFIRMED"
}

#' Reconcile non-terminal update jobs for an asset against the agent's own
#' updater job records (GET /api/job-status?request_id=<job_id>,
#' agent action-status fallback).  Without this a job stays DISPATCHED
#' forever — the node has no channel to
#' push results back.  Maps updater states onto the server lifecycle:
#'   queued -> ACCEPTED, running -> INSTALLING, success -> SUCCESS (after a
#'   one-shot version+health check), failed -> FAILED, no record older than
#'   600s -> UNCONFIRMED.
cops_agent_update_jobs_refresh <- function(asset, con = NULL) {
  if (is.null(asset)) return(invisible(FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  jobs <- cops_agent_update_jobs(asset$asset_id, con = con)
  if (!is.data.frame(jobs) || !nrow(jobs)) return(invisible(FALSE))
  open <- jobs[!jobs$state %in% AGENT_UPDATE_TERMINAL, , drop = FALSE]
  if (!nrow(open)) return(invisible(FALSE))
  now <- Sys.time()
  for (i in seq_len(nrow(open))) {
    job <- as.list(open[i, , drop = FALSE])
    res <- cops_updater_job_status(asset, job$job_id, timeout = 8L)
    # Updater envelope is {ok, data:{job}}; the legacy action-status
    # endpoint returned {ok, job} — accept either nesting.
    pj <- if (isTRUE(res$ok))
      res$output$job %||% res$output$data$job %||% NULL else NULL
    # Registry timestamps are ISO ("YYYY-MM-DDTHH:MM:SSZ"); rows touched by
    # raw SQL may carry sqlite's "YYYY-MM-DD HH:MM:SS" — accept both.
    parse_ts <- function(x) {
      t <- suppressWarnings(as.POSIXct(x, format = "%Y-%m-%dT%H:%M:%SZ",
                                     tz = "UTC"))
      if (is.na(t)) t <- suppressWarnings(as.POSIXct(
        x, format = "%Y-%m-%d %H:%M:%S", tz = "UTC"))
      t
    }
    dispatched_at <- parse_ts(job$dispatched_at %||% job$created_at %||% NA)
    age <- if (is.na(dispatched_at)) Inf else
      as.numeric(difftime(now, dispatched_at, units = "secs"))
    # Heartbeat evidence is authoritative and needs no agent API at all —
    # the whole point of a manual/dark update is that :3835 may never
    # answer.  A post-dispatch beat carrying the desired version is
    # SUCCESS; for "latest" jobs a post-dispatch beat from a restarted
    # process (agent_uptime_s < job age) proves the update ran its course.
    want <- cops_registry_str(job$desired_version %||% "")
    iv <- cops_registry_str(asset$installed_version %||% "")
    ls_ts <- parse_ts(asset$last_seen %||% NA)
    beat_after_dispatch <- !is.na(ls_ts) && !is.na(dispatched_at) &&
      as.numeric(difftime(ls_ts, dispatched_at, units = "secs")) > -30
    up <- suppressWarnings(as.numeric(asset$agent_uptime_s %||% NA))
    restarted <- is.finite(up) && is.finite(age) && up < max(age - 15, 0)
    version_match <- !is.na(want) && nzchar(want) &&
      !identical(want, "latest") && !is.na(iv) && identical(iv, want)
    if (beat_after_dispatch &&
        (version_match ||
         (identical(want, "latest") && restarted &&
          !is.na(iv) && nzchar(iv)))) {
      cops_agent_update_job_state(job$job_id, "SUCCESS",
        sprintf("heartbeat verified version=%s", iv), con = con)
      next
    }
    # One manual attempt per job: channel flips to 'manual' when the
    # fallback is launched, which also stops reconcile re-launching it.
    # Disabled by default (COPS_AGENT_UPDATE_SSH_FALLBACK=1 to re-enable):
    # jobs then settle FAILED/UNCONFIRMED with the evidence, no SSH.
    is_manual <- identical(as.character(job$channel %||% ""), "manual")
    launch_manual <- function(why) {
      if (is_manual || !cops_agent_update_ssh_fallback_enabled())
        return(FALSE)
      launched <- tryCatch(
        cops_agent_update_manual_start(
          asset, job$job_id,
          as.character(job$desired_version %||% "latest")),
        error = function(e) FALSE)
      if (isTRUE(launched)) {
        cops_registry_exec(con,
          "UPDATE update_jobs SET channel = 'manual' WHERE job_id = ?",
          list(job$job_id))
        cops_agent_update_job_state(job$job_id, "DISPATCHED",
          sprintf("%s; manual ssh update in progress", why), con = con)
      }
      isTRUE(launched)
    }
    if (is.null(pj)) {
      # No updater record.  Two causes: the job never reached the node, or
      # the updater restarted mid-flight and the transient unit's record
      # was not written.  Verify the agent's own API answer and heartbeat
      # evidence before deciding anything.
      ver <- cops_agent_get_first(asset, "/api/v1/agent/version",
                                  timeout = 8L)
      health <- cops_agent_get_first(asset, "/api/v1/agent/health",
                                     timeout = 8L)
      agent_up <- isTRUE(ver$ok) && isTRUE(health$ok)
      if (agent_up) {
        v <- as.character(ver$output$version %||%
                          ver$output$data$version %||% "")
        want <- as.character(job$desired_version %||% "")
        up <- suppressWarnings(as.numeric(
          health$output$uptime_s %||% health$output$data$uptime_s %||% NA))
        ok_ver <- if (nzchar(want) && !identical(want, "latest"))
          identical(v, want)
        else is.finite(up) && is.finite(age) && up < age  # restarted mid-job
        if (ok_ver) {
          cops_agent_update_job_state(job$job_id, "SUCCESS",
            sprintf("version=%s health=ok%s", v,
                    if (is_manual) " (manual verify)" else ""),
            con = con)
          cops_registry_upsert_asset(list(
            asset_id = asset$asset_id,
            installed_version = cops_registry_str(v)), con = con)
          next
        }
      }
      if (is_manual) {
        # The manual worker writes the terminal state itself; reconcile
        # settles it only if the worker died or its result never verified.
        # Heartbeat evidence at the top of the loop already settled any
        # job whose agent came back beating the desired version.
        if (is.finite(age) && age > 900) {
          if (agent_up) {
            cops_agent_update_job_state(job$job_id, "FAILED",
              sprintf("manual update did not take; agent reports version=%s",
                      v), con = con)
          } else {
            cops_agent_update_job_state(job$job_id, "UNCONFIRMED",
              "manual update worker exited without a result and agent is unreachable",
              con = con)
          }
        }
        next
      }
      # Wait-for-heartbeat policy — an updater-less job is never timed
      # out on the API poll alone:
      #   * agent still beating the OLD version: the update either never
      #     started or finished without taking.  A restart detected via
      #     agent_uptime_s, or a long grace window, -> manual fallback.
      #   * agent fully dark since dispatch: mid pip install or dead —
      #     keep waiting until the beat gap exceeds the offline threshold.
      if (beat_after_dispatch) {
        still_old <- !is.na(iv) && nzchar(iv) &&
          !(identical(want, "latest") || identical(iv, want))
        if (still_old && ((restarted && age > 180) ||
                          (is.finite(age) && age > 900))) {
          if (!launch_manual(sprintf(
                "agent still reports version=%s; no updater job record", iv))) {
            cops_agent_update_job_state(job$job_id, "FAILED",
              sprintf(paste0("agent still reports version=%s after update ",
                             "attempt; no updater job record (automatic ",
                             "SSH fallback disabled)"), iv), con = con)
          }
        }
      } else if (is.finite(age) && age > 900) {
        offline <- as.numeric(cops_site()$agent_offline_sec %||% 7200)
        dark <- if (is.na(ls_ts)) Inf else
          as.numeric(difftime(now, ls_ts, units = "secs"))
        if (dark > offline &&
            !launch_manual(
              "no updater record and no heartbeat since dispatch")) {
          cops_agent_update_job_state(job$job_id, "UNCONFIRMED",
            "no updater record and no heartbeat since dispatch", con = con)
        }
      }
      next
    }
    st <- as.character(pj$state %||% "")
    if (st == "queued") {
      cops_agent_update_job_state(job$job_id, "ACCEPTED", "", con = con)
    } else if (st == "running") {
      # The staged update script reports its phase in the job detail —
      # map it onto the lifecycle so the UI shows real progress.
      pjd <- substr(as.character(pj$detail %||% ""), 1, 200)
      phase <- if (grepl("restarting cops-(agent|updater)", pjd)) {
        "RESTARTING"
      } else if (grepl("pip install|verifying install", pjd)) {
        "INSTALLING"
      } else if (grepl("resolving|download|staged", pjd)) {
        "DOWNLOADING"
      } else {
        "INSTALLING"
      }
      cops_agent_update_job_state(job$job_id, phase, pjd, con = con)
    } else if (st == "failed") {
      detail <- substr(as.character(
        pj$detail %||% "pip install failed"), 1, 500)
      if (!launch_manual(sprintf("updater job failed: %s",
                                 substr(detail, 1, 200)))) {
        cops_agent_update_job_state(job$job_id, "FAILED", detail, con = con)
      }
    } else if (st == "success") {
      ver <- cops_agent_get_first(asset, "/api/v1/agent/version",
                                  timeout = 8L)
      health <- cops_agent_get_first(asset, "/api/v1/agent/health",
                                     timeout = 8L)
      if (isTRUE(ver$ok) && isTRUE(health$ok)) {
        cops_agent_update_job_state(job$job_id, "SUCCESS",
          sprintf("version=%s health=ok",
                  as.character(ver$output$version %||% ver$output$data$version %||% "?")),
          con = con)
        cops_registry_upsert_asset(list(
          asset_id = asset$asset_id,
          installed_version = cops_registry_str(
            ver$output$version %||% ver$output$data$version %||% NA)),
          con = con)
      } else if (is.finite(age) && age > 600) {
        cops_agent_update_job_state(job$job_id, "UNCONFIRMED",
          "updater job succeeded but agent did not answer verify",
          con = con)
      } else {
        cops_agent_update_job_state(job$job_id, "VERIFYING", "", con = con)
      }
    }
  }
  invisible(TRUE)
}

# --- Manual SSH fallback ------------------------------------------------------

#' Reconcile every non-terminal update job against the nodes'
#' updater records — run once per refresh cycle so jobs cannot sit DISPATCHED
#' forever when nobody is watching the Updates tab.  Bounded work per call:
#' each asset costs at most a few short HTTP reads.
cops_agent_update_jobs_reconcile <- function(max_assets = 32L,
                                             budget_s = 120L) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  # FIFO by oldest open job per asset — an unordered DISTINCT returns the
  # same 32 rows every pass, so beyond-cap assets starve forever.
  open <- tryCatch(cops_registry_query(con, sprintf(
    paste0("SELECT asset_id, MIN(created_at) AS first_open FROM update_jobs ",
           "WHERE state NOT IN (%s) GROUP BY asset_id ORDER BY first_open"),
    paste(sprintf("'%s'", AGENT_UPDATE_TERMINAL), collapse = ","))),
    error = function(e) NULL)
  if (is.null(open) || !nrow(open)) return(invisible(0L))
  started <- Sys.time()
  done <- 0L
  for (aid in head(open$asset_id, max_assets)) {
    # Dead agents cost a connect-timeout per route candidate — cap the
    # sweep by wall-clock so a wave of stale assets can't stall the tick.
    if (as.numeric(difftime(Sys.time(), started, units = "secs")) > budget_s)
      break
    asset <- tryCatch(cops_registry_get_asset(aid, con),
                      error = function(e) NULL)
    if (is.null(asset)) next
    tryCatch(cops_agent_update_jobs_refresh(asset, con = con),
             error = function(e) NULL)
    done <- done + 1L
  }
  invisible(done)
}

#' Launch the manual SSH update as a detached worker (bin/cops-collect
#' agent-update-manual) — the worker writes the terminal job state.
#' Returns TRUE when the background process was launched.
cops_agent_update_manual_start <- function(asset, job_id,
                                           desired_version = "latest") {
  base <- tryCatch(cops_site()$app_dir, error = function(e) "")
  if (!nzchar(cops_or_dash(base, ""))) base <- "/opt/COPS"
  # NOT tempdir() — R deletes a process's tempdir on exit, and the spawning
  # process (rollout-tick, Shiny) exits while the detached worker is still
  # starting: the payload AND its out/err redirect targets vanish and the
  # worker dies before it can write a terminal state.
  state <- tryCatch(cops_site()$lib_dir, error = function(e) "")
  if (!nzchar(cops_or_dash(state, ""))) state <- "/var/lib/cops"
  workdir <- file.path(state, "agent-manual")
  dir.create(workdir, recursive = TRUE, showWarnings = FALSE)
  stamp <- format(Sys.time(), "%Y%m%d_%H%M%OS3")
  prefix <- file.path(workdir, sprintf("cops-agent-manual-%s-%s",
                                       stamp, job_id))
  payload <- paste0(prefix, ".json")
  jsonlite::write_json(list(
    asset_id = as.character(asset$asset_id),
    job_id = as.character(job_id),
    desired_version = as.character(desired_version)),
    payload, auto_unbox = TRUE)
  cops_start_background(
    sprintf("%s agent-update-manual %s",
            shQuote(file.path(base, "bin", "cops-collect")),
            shQuote(payload)),
    paste0(prefix, ".out"), paste0(prefix, ".err"),
    paste0(prefix, ".pid"))
}

#' Newest cops-agent version published to the package repo — the source
#' of truth for "latest" on dev builds (the releases table only tracks
#' registered production/canary releases).  "" when unreadable.
cops_agent_latest_published_version <- function() {
  pkg_dir <- file.path(
    Sys.getenv("COPS_AGENT_REPO_DIR", "/var/lib/cops/agent-repo"),
    "pypi", "packages")
  whl <- basename(Sys.glob(file.path(pkg_dir, "cops_agent-*.whl")))
  vers <- sub("^cops_agent-([^-]+)-.*$", "\\1", whl)
  vers <- vers[grepl("^[0-9]", vers)]
  if (!length(vers)) return("")
  vers[order(numeric_version(sub("\\.dev(\\d+)$", ".0.\\1", vers)),
             decreasing = TRUE)][1]
}

#' Version equality across packaging eras — the RPM agent reported
#' "1.1.0-0.dev10" where pip reports "1.1.0.dev10" for the same build.
cops_agent_version_eq <- function(a, b) {
  norm <- function(x) gsub("-0\\.", ".", cops_registry_str(x %||% ""))
  identical(norm(a), norm(b))
}

#' One SSH hop to a node running the remote installer command — extracted
#' so tests can stub the transport.  Returns system2's output with its
#' status attribute (absent attr = exit 0).
cops_agent_ssh_run <- function(host, remote) {
  system2(Sys.which("ssh"),
          c("-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "LogLevel=QUIET",
            host, remote),
          stdout = TRUE, stderr = TRUE)
}

#' Manual agent update over the admin SSH channel — used when the API
#' dispatch cannot reach the agent (stale, offline, TLS mismatch, no
#' updater).  Re-runs the canonical edge installer in --migrate mode on
#' the node: pip-installs cops-agent + cops-updater, removes the legacy
#' RPM/privd when present, preserves the existing enrollment.  Success is
#' verified over the agent API (version + health) — an install the agent
#' never confirms is reported as failure with the SSH error attached,
#' never a silent "ok".
#'
#' Runs in the detached worker spawned by cops_agent_update_manual_start;
#' safe to call synchronously from bin/cops-collect.
cops_agent_update_manual <- function(asset, job_id,
                                     desired_version = "latest",
                                     verify_wait_s = 90L) {
  if (is.null(asset)) return(list(ok = FALSE, message = "unknown asset"))
  hosts <- cops_agent_route_candidates(asset)
  if (!length(hosts)) {
    return(list(ok = FALSE, message = "no agent route"))
  }
  edge <- cops_or_dash(tryCatch(cops_mgmt_edge(), error = function(e) ""), "")
  if (!nzchar(edge)) {
    return(list(ok = FALSE, message = "no management edge configured"))
  }
  ssh <- Sys.which("ssh")
  if (!nzchar(ssh)) {
    return(list(ok = FALSE, message = "ssh client not found"))
  }
  # Edge candidates: the configured URL (often a bind IP) may be unroutable
  # from the node's segment while the management hostname still resolves to
  # a reachable address — try both.  The edge rewrites install.sh's default
  # server to the fetching host, so each candidate is self-consistent.
  e_hostport <- sub("/.*$", "", sub("^https?://", "", edge))
  e_port <- if (grepl(":", e_hostport)) sub("^.*:", "", e_hostport) else "443"
  mgmt <- cops_registry_str(tryCatch(cops_site()$mgmt,
                                     error = function(e) "") %||% "")
  edges <- unique(c(edge, if (nzchar(mgmt))
    sprintf("https://%s:%s", mgmt, e_port)))
  # Resolve "latest" against the published wheel index so verification
  # compares a concrete version — accepting any healthy answer credited a
  # job whose install silently never ran (the pre-update agent answers
  # fine while the migrate is still mid-flight).  The resolved version is
  # also passed to the installer so pip installs the EXACT requested build —
  # an unpinned run could exit 0 having changed nothing.
  want <- as.character(desired_version %||% "latest")
  if (identical(want, "latest"))
    want <- cops_agent_latest_published_version()
  ver_arg <- if (nzchar(want)) sprintf(" --version %s", shQuote(want)) else ""
  # Download-then-run: `curl | bash` masks a failed fetch (bash exits 0 on
  # empty stdin) — the install must only be credited when curl AND the
  # installer both succeed.
  remote <- sprintf(paste0(
    "rc=1; for e in %s; do ",
    "curl -fsSLk --connect-timeout 10 \"$e/install.sh\" ",
    "-o /tmp/.cops-agent-install.sh || continue; ",
    "for try in 1 2; do ",
    "bash /tmp/.cops-agent-install.sh --migrate%s || continue; ",
    # Assert the migrated end-state — a run that leaves the RPM/privd in
    # place while pip lands is a partial install, not a migration.
    "rpm -q cops-target-agent >/dev/null 2>&1 && continue; ",
    "systemctl is-active --quiet cops-updater || continue; ",
    "rc=0; break; done; [ $rc = 0 ] && break; ",
    "done; rm -f /tmp/.cops-agent-install.sh; exit $rc"),
    paste(edges, collapse = " "), ver_arg)
  pre_ver <- cops_registry_str(asset$installed_version %||% "")
  version_ok <- function(v) {
    v <- cops_registry_str(v %||% "")
    if (!nzchar(v) || identical(v, "?")) return(FALSE)
    if (nzchar(want)) return(cops_agent_version_eq(v, want))
    # "latest" unresolvable (repo unreadable): require the version to at
    # least differ from what ran before the install.
    !identical(v, pre_ver)
  }
  last_err <- "manual update failed"
  for (host in hosts) {
    install_started <- Sys.time()
    out <- cops_agent_ssh_run(host, remote)
    rc <- attr(out, "status") %||% 0L
    if (!identical(as.integer(rc), 0L)) {
      last_err <- sprintf("%s: %s", host,
        cops_or_dash(tail(c(out), 3), "ssh/install failed"))
      next
    }
    # The installer's own output is evidence, not success — verify over the
    # API that the agent came back healthy with a version.  Nodes needing
    # manual fallback are often API-unreachable by definition, so also
    # accept a fresh post-install heartbeat carrying the desired version.
    deadline <- Sys.time() + verify_wait_s
    repeat {
      ver <- cops_agent_get_first(asset, "/api/v1/agent/version",
                                  timeout = 8L)
      health <- cops_agent_get_first(asset, "/api/v1/agent/health",
                                     timeout = 8L)
      if (isTRUE(ver$ok) && isTRUE(health$ok)) {
        v <- as.character(ver$output$version %||% "?")
        if (version_ok(v)) {
          tryCatch(cops_registry_upsert_asset(list(
            asset_id = asset$asset_id,
            installed_version = cops_registry_str(v))),
            error = function(e) NULL)
          return(list(ok = TRUE,
                      message = sprintf("%s updated to %s via install.sh --migrate",
                                        host, v)))
        }
        # Healthy but still the old build — the staged install/restart is
        # still in flight; keep polling until the deadline.
      }
      fresh <- tryCatch(cops_registry_get_asset(asset$asset_id),
                        error = function(e) NULL)
      fv <- cops_registry_str(fresh$installed_version %||% "")
      fts <- suppressWarnings(as.numeric(as.POSIXct(
        as.character(fresh$last_seen %||% ""), tz = "UTC")))
      if (nzchar(fv) && !is.na(fts) &&
          fts > as.numeric(install_started) - 30 && version_ok(fv)) {
        return(list(ok = TRUE, message = sprintf(
          "%s updated to %s via install.sh --migrate (heartbeat-verified)",
          host, fv)))
      }
      if (Sys.time() > deadline) break
      Sys.sleep(5)
    }
    last_err <- sprintf(
      "%s: install reported ok but agent did not answer verify (%s)",
      host, cops_or_dash(tail(c(out), 2), ""))
  }
  list(ok = FALSE, message = last_err)
}

#' Job status for the UI/REST route.
cops_svc_agent_update_status <- function(job_id, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  df <- cops_registry_query(con,
    "SELECT * FROM update_jobs WHERE job_id = ?", list(job_id))
  if (nrow(df) == 0L) return(cops_error("not_found", "unknown job"))
  if (!df$state[1L] %in% AGENT_UPDATE_TERMINAL) {
    asset <- cops_registry_get_asset(df$asset_id[1L], con)
    tryCatch(cops_agent_update_jobs_refresh(asset, con = con),
             error = function(e) NULL)
    df <- cops_registry_query(con,
      "SELECT * FROM update_jobs WHERE job_id = ?", list(job_id))
  }
  list(ok = TRUE, data = as.list(df[1L, , drop = FALSE]))
}

#' Release registration (release hook) — records the release, then returns
#' the rollout plan.  It NEVER runs pip itself.
cops_svc_release_register <- function(version, channel = "production",
                                      notes = "", actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  cops_agent_release_register(version, channel, notes, actor)
  list(ok = TRUE, data = list(version = version, channel = channel,
                              rollout = cops_agent_rollout_plan(version,
                                                                channel)))
}

#' Rollout plan: which rings/assets a release should update, honoring
#' per-asset update_policy (manual/notify/canary/automatic/pinned).
cops_agent_rollout_plan <- function(version, channel = "production") {
  fleet <- cops_agent_fleet()
  rings <- list(ring0 = character(0), ring1 = character(0),
                ring2 = character(0), ring3 = character(0),
                ring4 = character(0), ring5 = character(0))
  if (!is.data.frame(fleet) || !nrow(fleet)) return(rings)
  for (i in seq_len(nrow(fleet))) {
    a <- as.list(fleet[i, , drop = FALSE])
    policy <- as.character(a$update_policy %||% "manual")
    if (policy %in% c("manual", "pinned", "notify")) next
    prof <- as.character(a$profile %||% "generic")
    ring <- switch(prof,
      controller = "ring5",
      login = "ring4",
      hypervisor = "ring4",
      `vm-guest` = "ring3",
      compute = if (identical(a$update_channel, "canary")) "ring1" else "ring2",
      "ring0")
    rings[[ring]] <- c(rings[[ring]], as.character(a$asset_id))
  }
  rings
}

# --- Automatic rollout advance ------------------------------------------------

AGENT_UPDATE_TERMINAL <- c("SUCCESS", "FAILED", "UNCONFIRMED",
                           "ROLLED_BACK")

#' Latest update job for an asset+version, or NULL.
cops_agent_update_job_for <- function(asset_id, version, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(con,
    paste0("SELECT * FROM update_jobs WHERE asset_id = ? AND ",
           "desired_version = ? ORDER BY created_at DESC LIMIT 1"),
    list(asset_id, version))
  if (nrow(df) == 0L) return(NULL)
  as.list(df[1L, , drop = FALSE])
}

#' Advance one rollout step: dispatch update jobs for the FIRST incomplete
#' ring only.  Completion is evidenced by heartbeats (installed_version +
#' healthy status), never by a zero exit code.  One attempt per asset per
#' version — a FAILED/UNCONFIRMED job stalls the ring for operator review
#' instead of retrying forever.  Called once per refresh cycle; each call is
#' O(fleet) registry reads with no blocking verification.
#'
#' Returns the ring that was dispatched (or NULL when everything is done).
cops_agent_rollout_tick <- function(version, channel = "production",
                                    max_dispatch = 25L) {
  if (!nzchar(version %||% "")) return(invisible(NULL))
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  plan <- cops_agent_rollout_plan(version, channel)
  fleet <- cops_agent_fleet()
  cur <- if (is.data.frame(fleet) && nrow(fleet)) {
    stats::setNames(as.character(fleet$installed_version %||% ""),
                    as.character(fleet$asset_id))
  } else character(0)
  dispatched <- 0L
  for (ring in names(plan)) {
    pending <- Filter(Negate(is.null), lapply(plan[[ring]], function(aid) {
      if (identical(cur[[aid]], version)) return(NULL)   # already at version
      job <- cops_agent_update_job_for(aid, version, con)
      # One attempt per asset: any prior job (running or failed) stalls here.
      if (!is.null(job)) return(NULL)
      aid
    }))
    if (!length(pending)) next  # ring complete -> advance next tick
    for (aid in pending) {
      if (dispatched >= max_dispatch) break
      asset <- cops_registry_get_asset(aid, con)
      if (is.null(asset)) next
      job_id <- cops_agent_update_job_create(aid, "rollout-engine",
                                             version, channel)
      d <- cops_agent_dispatch_update(asset, job_id, version, channel)
      cops_agent_update_job_state(
        job_id, if (isTRUE(d$ok)) "DISPATCHED" else "FAILED",
        if (isTRUE(d$ok)) d$request_id %||% "" else d$message %||% "")
      dispatched <- dispatched + 1L
    }
    return(invisible(ring))
  }
  invisible(NULL)
}

#' Rollout progress snapshot for the UI: per-ring counts for a version.
cops_agent_rollout_status <- function(version, channel = "production") {
  plan <- cops_agent_rollout_plan(version, channel)
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  fleet <- cops_agent_fleet()
  cur <- if (is.data.frame(fleet) && nrow(fleet)) {
    stats::setNames(as.character(fleet$installed_version %||% ""),
                    as.character(fleet$asset_id))
  } else character(0)
  lapply(names(plan), function(ring) {
    aids <- plan[[ring]]
    jobs <- lapply(aids, function(aid)
      cops_agent_update_job_for(aid, version, con))
    states <- vapply(jobs, function(j) if (is.null(j)) "" else
      as.character(j$state %||% ""), character(1))
    list(
      ring = ring, total = length(aids),
      done = sum(vapply(aids, function(aid)
        identical(cur[[aid]], version), logical(1))),
      in_flight = sum(!states %in% c("", AGENT_UPDATE_TERMINAL)),
      failed = sum(states %in% c("FAILED", "UNCONFIRMED", "ROLLED_BACK")))
  })
}
