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

AGENT_UPDATE_STATES <- c("QUEUED", "PREFLIGHT", "DISPATCHED", "ACCEPTED",
                         "DOWNLOADING", "INSTALLING", "RESTARTING",
                         "VERIFYING", "HEARTBEAT_WAITING", "COMPLETED",
                         "SUCCESS", "FAILED", "UNCONFIRMED",
                         "ROLLED_BACK")
# COMPLETED is the canonical terminal-success name (rollout lifecycle);
# SUCCESS rows are the identical terminal state from before the rename
# and are accepted everywhere COMPLETED is.
AGENT_UPDATE_SUCCESS <- c("COMPLETED", "SUCCESS")

# Interactive reconcile guards — cops_agent_update_jobs_refresh() is
# called from serving processes (Shiny event loop, API handlers) on
# every agent-detail view and job-status poll.  During a fleet update
# most agents are mid-reinstall and dark, so unbounded probes turned
# every poll into stacked connect timeouts that stalled the whole app.
# Interactive calls get a wall-clock probe budget; an asset whose round
# produced zero contact cools off for COPS_AGENT_PROBE_COOLDOWN_S so
# repeated polls serve registry state instead of re-timing-out.
COPS_AGENT_PROBE_BUDGET_S <- 5
COPS_AGENT_PROBE_COOLDOWN_S <- 15
.cops_agent_probe_cool <- new.env(parent = emptyenv())

cops_agent_probe_cooling <- function(asset_id) {
  stamp <- .cops_agent_probe_cool[[cops_registry_str(asset_id %||% "")]]
  if (is.null(stamp)) return(FALSE)
  left <- COPS_AGENT_PROBE_COOLDOWN_S -
    as.numeric(difftime(Sys.time(), stamp, units = "secs"))
  is.finite(left) && left > 0
}

#' Stable error codes — every stage failure maps to exactly one code so
#' Jobs can show a concise classified message instead of raw curl text.
AGENT_UPDATE_ERROR_CODES <- c(
  "UPDATE_REPLAY",              # request_id already consumed by the updater
  "UPDATE_TARGET_MISMATCH",     # updater target does not match the agent
  "TLS_NAME_MISMATCH",          # cert SAN does not cover the selected name
  "TLS_UNKNOWN_CA",             # agent cert chain not verifiable
  "TRUST_MIGRATION_REQUIRED",   # node does not trust the management CA
  "TLS_HANDSHAKE_FAILED",       # other TLS failure (kept distinct from CA)
  "UPDATER_UNREACHABLE",        # no route/TLS candidate answered :3837
  "UPDATER_API_ERROR",          # updater refused the request
  "UPDATER_API_INCOMPATIBLE",   # updater API too old for this flow
  "PACKAGE_RELEASE_UNAVAILABLE",# exact version not published/deployable
  "PACKAGE_DOWNLOAD_FAILED",    # pip could not fetch the wheel
  "PACKAGE_INSTALL_FAILED",     # pip install failed
  "SERVICE_RESTART_FAILED",     # unit did not come back after restart
  "VERSION_VERIFY_FAILED",      # running version != desired version
  "HEALTH_VERIFY_FAILED",       # agent health never returned ok
  "HEARTBEAT_VERIFY_FAILED",    # no fresh heartbeat carrying desired version
  "AGENT_UNAVAILABLE",          # agent dark/unreachable
  "UPDATER_JOB_FAILED",         # updater-side job record reported failed
  "INVALID_VERSION",            # no exact version (or unresolved "latest")
  "PROFILE_RECONCILIATION_FAILED", # auto mode: detected != effective
  "PROFILE_SCHEMA_STALE"        # detector_schema behind installed detector
)

#' Resolve the deployable exact version: "latest"/"" maps to the newest
#' registered AVAILABLE release whose wheel is published — never
#' dispatched literally.  One channel (production); the `channel`
#' argument is accepted for compatibility and never steers resolution.
#' An unregistered wheel is still dispatchable by EXACT version — that
#' is the development escape hatch: build a .dev wheel and push it to a
#' node by name before registering the production release.
#' Returns list(ok, version, error_code, reason).
cops_agent_update_resolve_version <- function(desired_version,
                                              channel = NULL) {
  want <- cops_registry_str(desired_version %||% "")
  if (is.na(want) || !nzchar(want) || identical(want, "latest")) {
    want <- cops_agent_update_latest_for_channel()
    if (!nzchar(cops_or_dash(want, ""))) {
      # Diagnostic: registered-but-unbuilt releases are the common cause —
      # name them so the operator sees the publish step, not a mystery.
      pending <- tryCatch({
        con <- cops_registry_db(); cops_registry_init(con)
        on.exit(cops_registry_close(con))
        cops_registry_query(con,
          "SELECT version FROM releases WHERE state = 'AVAILABLE'",
          list())$version
      }, error = function(e) character(0))
      hint <- if (length(pending)) sprintf(
        paste0(" (release %s registered AVAILABLE but its wheel was never ",
               "built — publish it with bin/cops-repo-publish)"),
        paste(pending, collapse = ", ")) else ""
      return(list(ok = FALSE, version = "", error_code = "INVALID_VERSION",
                  reason = paste0(
                    "no published cops-agent wheel to resolve 'latest'",
                    hint)))
    }
  }
  res <- cops_agent_release_available(want)
  if (isTRUE(res$ok))
    res$channel <- cops_update_release_channel(res$version)
  res
}

#' Newest deployable version: the newest registered AVAILABLE release
#' whose wheel exists in the package index.  One channel (production) —
#' the `channel` argument is accepted and ignored.  "" when nothing
#' qualifies.
cops_agent_update_latest_for_channel <- function(channel = NULL) {
  pkg_dir <- file.path(
    Sys.getenv("COPS_AGENT_REPO_DIR", "/var/lib/cops/agent-repo"),
    "pypi", "packages")
  whl <- basename(Sys.glob(file.path(pkg_dir, "cops_agent-*.whl")))
  have <- sub("^cops_agent-([^-]+)-.*$", "\\1", whl)
  rel <- tryCatch({
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    cops_registry_query(con,
      paste0("SELECT version FROM releases ",
             "WHERE channel = 'production' AND state = 'AVAILABLE'"),
      list())
  }, error = function(e) data.frame())
  if (!is.data.frame(rel) || !nrow(rel)) return("")
  vers <- intersect(as.character(rel$version), have)
  vers <- vers[grepl("^[0-9]", vers)]
  if (!length(vers)) return("")
  vers[order(numeric_version(sub("\\.dev(\\d+)$", ".0.\\1", vers)),
             decreasing = TRUE)][1]
}

#' Classify a curl transport failure into a stable update error code +
#' concise message.  Raw curl text never becomes the primary UI error.
cops_agent_update_classify <- function(output, what = "updater") {
  txt <- cops_or_dash(as.character(output)[1L], "transport failure")
  low <- tolower(txt)
  cls <- function(code, msg) list(code = code, message = msg, raw = txt)
  if (grepl("alternative certificate subject name|subject name.*match|ssl: no alternative", low) ||
      grepl("curl: \\(51\\)", low))
    return(cls("TLS_NAME_MISMATCH",
               "TLS hostname verification failed (certificate SAN does not cover the selected name)"))
  if (grepl("tlsv1 alert unknown ca|unknown ca", low))
    return(cls("TRUST_MIGRATION_REQUIRED",
               "node does not trust the current management CA — manual reinstall/migrate required"))
  if (grepl("certificate verify failed|self.signed|unable to get local issuer", low) ||
      grepl("curl: \\(60\\)", low))
    return(cls("TLS_UNKNOWN_CA", "agent certificate chain not verifiable"))
  if (grepl("ssl|tls|handshake", low))
    return(cls("TLS_HANDSHAKE_FAILED", "TLS handshake failed"))
  if (grepl("could not resolve|name or service not known", low))
    return(cls("UPDATER_UNREACHABLE",
               sprintf("%s name does not resolve", what)))
  if (grepl("connection refused|couldn.t connect|failed to connect", low))
    return(cls("UPDATER_UNREACHABLE",
               sprintf("%s endpoint refused the connection", what)))
  if (grepl("timed out|timeout|operation timed", low))
    return(cls("UPDATER_UNREACHABLE",
               sprintf("%s endpoint timed out", what)))
  if (grepl("duplicate request_id|replay", low))
    return(cls("UPDATE_REPLAY", "request_id already consumed (replay protection)"))
  cls("UPDATER_UNREACHABLE",
      sprintf("%s transport failure: %s", what, substr(txt, 1, 120)))
}

#' Classify an updater API-level refusal (ok FALSE with an error body).
cops_agent_update_classify_api <- function(msg) {
  low <- tolower(cops_or_dash(msg, ""))
  if (grepl("duplicate request_id|replay", low))
    return(list(code = "UPDATE_REPLAY",
                message = "request_id already consumed (replay protection)"))
  if (grepl("target|identity", low) && grepl("mismatch|not.*match", low))
    return(list(code = "UPDATE_TARGET_MISMATCH",
                message = cops_or_dash(msg, "update target mismatch")))
  if (grepl("version|package|release", low) && grepl("unavailable|not found|unknown", low))
    return(list(code = "PACKAGE_RELEASE_UNAVAILABLE",
                message = cops_or_dash(msg, "requested release unavailable")))
  if (grepl("expired|ttl|stale", low))
    return(list(code = "UPDATER_API_ERROR",
                message = cops_or_dash(msg, "update request expired before dispatch")))
  list(code = "UPDATER_API_ERROR",
       message = cops_or_dash(msg, "updater refused the update"))
}

#' Route a failed cops_curl_get_json result to the right classifier.
#' cops_curl_get_json returns output as a parsed list only when the API
#' envelope survived; API refusals arrive as the unwrapped message string
#' and transport failures as raw curl text ("curl: (N) ..." or a curl
#' error line).  A string that does not look like curl output is treated
#' as an API refusal so the refusal reason reaches the UI.
cops_agent_update_classify_failure <- function(output, what = "updater") {
  if (is.list(output)) {
    msg <- output$error$message %||% output$message %||% "refused"
    return(cops_agent_update_classify_api(msg))
  }
  txt <- cops_or_dash(as.character(output)[1L], "")
  if (grepl("curl:|failed to connect|could not resolve|connection refused|timed out|timeout|ssl|tls|handshake",
            tolower(txt))) {
    c <- cops_agent_update_classify(output, what)
    return(list(code = c$code, message = c$message))
  }
  cops_agent_update_classify_api(txt)
}

#' Endpoint-aware GET across an asset's verified route endpoints — tries
#' each (tls_server_name + connect_address via --resolve) in preference
#' order.  `budget_s` caps total wall-clock across candidates — an
#' unreachable asset with several routes costs at most the budget, not
#' candidates × timeout.  Returns list(ok, output, endpoint, error_code).
cops_agent_fetch_first <- function(asset, path, timeout = 8L, query = "",
                                   port = NULL, budget_s = NULL) {
  tls <- cops_agent_tls(asset)
  eps <- cops_agent_endpoint_candidates(asset, path, port = port)
  if (!length(eps)) {
    return(list(ok = FALSE, output = "no agent route",
                error_code = "AGENT_UNAVAILABLE", endpoint = NULL))
  }
  deadline <- if (is.null(budget_s)) Inf else
    as.numeric(Sys.time()) + as.numeric(budget_s)
  last <- list(ok = FALSE, output = "no agent route",
               error_code = "UPDATER_UNREACHABLE", endpoint = NULL)
  for (ep in eps) {
    if (as.numeric(Sys.time()) >= deadline) break
    left <- deadline - as.numeric(Sys.time())
    u <- if (nzchar(query)) sprintf("%s?%s", ep$url, query) else ep$url
    res <- cops_curl_get_json(u, token = cops_exporter_token(),
                              timeout = min(timeout, max(1, ceiling(left))),
                              ca = tls$ca, cert = tls$cert, key = tls$key,
                              resolve = ep$resolve)
    res$endpoint <- ep
    if (isTRUE(res$ok) || is.list(res$output)) {
      res$error_code <- NA_character_
      return(res)
    }
    c <- cops_agent_update_classify(res$output)
    res$error_code <- c$code
    res$classified <- c$message
    last <- res
  }
  last
}

#' GET an agent endpoint trying every route candidate in turn — kept for
#' legacy call sites; new code should use cops_agent_fetch_first.
cops_agent_get_first <- function(asset, path, timeout = 8L, query = "",
                                 port = NULL, budget_s = NULL) {
  cops_agent_fetch_first(asset, path, timeout = timeout, query = query,
                         port = port, budget_s = budget_s)
}

#' Updater preflight — runs BEFORE any dispatch.  Probes the updater
#' API over every verified route endpoint, classifying TLS/trust
#' failures early (no pip is ever started on a broken trust path).
#' Returns list(ok, endpoint, error_code, message, preflight).
cops_agent_update_preflight <- function(asset, desired_version) {
  tls <- cops_agent_tls(asset)
  pf <- list(
    asset_id = cops_or_dash(asset$asset_id, ""),
    inventory_name = cops_or_dash(asset$inventory_name, ""),
    os_hostname = cops_or_dash(asset$os_hostname, ""),
    fqdn = cops_or_dash(asset$fqdn, ""),
    desired_version = desired_version,
    installed_version = cops_or_dash(asset$installed_version, ""),
    last_seen = cops_or_dash(asset$last_seen, ""),
    cert_fingerprint = substr(cops_or_dash(asset$certificate_fingerprint, ""), 1, 16),
    endpoints = list())
  eps <- cops_agent_endpoint_candidates(asset, "/api/version",
                                        port = cops_updater_port())
  if (!length(eps)) {
    pf$verdict <- "no agent route"
    return(list(ok = FALSE, endpoint = NULL,
                error_code = "UPDATER_UNREACHABLE",
                message = "no agent route registered", preflight = pf))
  }
  last <- list(code = "UPDATER_UNREACHABLE",
               message = "updater endpoint unreachable")
  for (ep in eps) {
    pf$endpoints[[length(pf$endpoints) + 1L]] <- list(
      tls_server_name = ep$tls_server_name,
      connect_address = ep$connect_address,
      source = ep$source, verified = isTRUE(ep$verified))
    res <- cops_curl_get_json(ep$url, token = cops_exporter_token(),
                              timeout = 8L, ca = tls$ca, cert = tls$cert,
                              key = tls$key, resolve = ep$resolve)
    if (!isTRUE(res$ok)) {
      last <- cops_agent_update_classify_failure(res$output, "updater")
      next
    }
    # TLS + SAN verified for this endpoint.  Now prove the management
    # client certificate is accepted: /api/job-status is role-gated — a
    # 404 (unknown request_id) is the success signal, a 403 means the
    # node does not accept our cert.
    qs <- sprintf("%s/api/job-status?request_id=__preflight__",
                  sub("/api/version$", "", ep$url))
    gate <- cops_curl_get_json(qs, token = cops_exporter_token(),
                               timeout = 8L, ca = tls$ca, cert = tls$cert,
                               key = tls$key, resolve = ep$resolve)
    gate_ok <- FALSE
    if (isTRUE(gate$ok)) {
      # should not happen (unknown request_id) — but authorized anyway
      gate_ok <- TRUE
    } else {
      # cops_curl_get_json unwraps API errors into a plain-string output —
      # accept a list body too, including an error field that is itself a
      # bare message string ({"error":"unknown request_id"}).
      gmsg <- tolower(cops_or_dash(if (is.list(gate$output)) {
        gate$output$error$message %||% gate$output$error %||%
          gate$output$message
      } else as.character(gate$output)[1L], ""))
      if (grepl("unknown request_id|not_found|not found", gmsg) &&
          !grepl("authoriz|forbidden|certificate", gmsg)) {
        gate_ok <- TRUE
      } else if (!grepl("authoriz|forbidden|certificate|denied|denial", gmsg)) {
        gc <- cops_agent_update_classify(gate$output, "updater")
        last <- list(code = gc$code, message = gc$message)
        next
      }
      # authorization-shaped refusal falls through to TRUST_MIGRATION_REQUIRED
    }
    if (!isTRUE(gate_ok)) {
      last <- list(code = "TRUST_MIGRATION_REQUIRED",
                   message = paste0(
                     "updater rejected the management client certificate — ",
                     "node needs a manual install.sh --migrate once"))
      next
    }
    ver <- res$output
    pf$updater_version <- cops_or_dash(ver$version, "")
    pf$updater_api <- cops_or_dash(ver$api_version, "")
    pf$endpoint <- list(tls_server_name = ep$tls_server_name,
                        connect_address = ep$connect_address,
                        port = ep$port)
    pf$verdict <- "ok"
    # Return the endpoint with a path-less base URL so dispatch appends
    # whichever path it needs.
    ep$url <- sub("/api/version$", "", ep$url)
    return(list(ok = TRUE, endpoint = ep, error_code = NA_character_,
                message = "", preflight = pf))
  }
  pf$verdict <- last$message
  list(ok = FALSE, endpoint = NULL, error_code = last$code,
       message = last$message, preflight = pf)
}

#' Create + dispatch an update job for an asset (single attempt or a
#' retry-linked next attempt when parent_id is given).
cops_svc_agent_update <- function(asset_id, desired_version = "latest",
                                  channel = "production", actor = "",
                                  parent_id = NULL, attempt = 1L,
                                  group_id = NULL,
                                  clean = FALSE) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  # Operator rollout pause — halts FUTURE dispatch only.  Update jobs
  # already DISPATCHED keep running and reconciling; pause never
  # recalls in-flight work.
  if (isTRUE(cops_agent_rollout_paused()$paused)) {
    return(list(ok = TRUE, paused = TRUE, dispatched = 0L,
                data = list(asset_id = asset_id, state = "PAUSED",
                  message = paste0("rollout paused — update not ",
                                   "dispatched; in-flight updates continue"))))
  }
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return(cops_error("not_found", "unknown asset"))
  # Exact version is mandatory — resolve "latest" against the one
  # (production) channel and verify the release gate before any job
  # exists.  The `channel` argument is API surface only — one channel
  # means it decides nothing.
  gate <- cops_agent_update_resolve_version(desired_version)
  if (!isTRUE(gate$ok)) {
    return(cops_error("invalid_request",
                      sprintf("%s: %s", gate$error_code, gate$reason),
                      data = list(error_code = gate$error_code)))
  }
  version <- gate$version
  rc <- "production"
  el <- cops_update_eligibility(asset, version, rc, mode = "manual")
  if (!isTRUE(el$eligible)) {
    return(cops_error(
      "not_eligible",
      sprintf("asset %s is not eligible for update: %s",
              cops_or_dash(asset$asset_id, asset_id), el$detail),
      data = list(error_code = toupper(el$reason))))
  }
  # Same-version dispatch always reaches the node: installed_version is
  # package-METADATA truth only — it stays correct on a node whose
  # on-disk install is corrupt (missing console scripts/files report
  # the same version).  The node-side stager is authoritative for
  # install health: healthy -> ALREADY_CURRENT (no pip), corrupt ->
  # REPAIRING.  A management-side skip would blind the repair path.
  # Idempotency: an identical update already in flight returns that job
  # instead of forking a duplicate (operation lock = type+asset+version).
  existing <- tryCatch(cops_agent_update_active_job(
    asset_id, version), error = function(e) NULL)
  if (!is.null(existing)) {
    return(list(ok = TRUE, duplicate = TRUE, data = list(
      job_id = existing$job_id, asset_id = asset_id,
      state = as.character(existing$state),
      request_id = cops_or_dash(existing$request_id, existing$job_id),
      message = "Already running")))
  }
  job_id <- cops_agent_update_job_create(asset_id, actor, version, rc,
                                         parent_id = parent_id,
                                         attempt = attempt,
                                         group_id = group_id)
  # PREFLIGHT — verify route/TLS/trust before anything is dispatched.
  cops_agent_update_job_state(job_id, "PREFLIGHT")
  pf <- cops_agent_update_preflight(asset, version)
  cops_agent_update_job_preflight(job_id, pf$preflight)
  if (!isTRUE(pf$ok)) {
    cops_agent_update_job_state(job_id, "FAILED", pf$message,
                                error_code = pf$error_code)
    return(cops_error("preflight_failed",
                      sprintf("%s: %s", pf$error_code, pf$message),
                      data = list(job_id = job_id,
                                  error_code = pf$error_code)))
  }
  # A pending desired_profile rides the dispatch: the node reprovisions
  # straight onto the operator's profile instead of reinstalling the old
  # role then re-setting it.  `auto` is mode-intent — pending until the
  # agent reports profile_mode=auto (clears an operator lock).
  dprof <- cops_registry_str(asset$desired_profile %||% "")
  eff   <- cops_registry_str(asset$profile %||% "")
  pm    <- tolower(cops_registry_str(asset$profile_mode %||% ""))
  dpend <- nzchar(dprof) && if (identical(dprof, "auto"))
    !identical(pm, "auto") else !identical(dprof, eff)
  dispatch <- cops_agent_dispatch_update(
    asset, job_id, version, rc, endpoint = pf$endpoint,
    clean = clean, profile = if (dpend) dprof else "")
  if (!isTRUE(dispatch$ok)) {
    cops_agent_update_job_state(job_id, "FAILED", dispatch$message,
                                error_code = dispatch$error_code)
    return(cops_error("backend_unreachable",
                      sprintf("%s: %s", cops_or_dash(dispatch$error_code,
                                                   "UPDATER_API_ERROR"),
                                        dispatch$message),
                      data = list(job_id = job_id,
                                  error_code = dispatch$error_code)))
  }
  cops_agent_update_job_state(job_id, "DISPATCHED",
                              dispatch$request_id %||% "")
  list(ok = TRUE, data = list(job_id = job_id, asset_id = asset_id,
                              state = "DISPATCHED",
                              request_id = dispatch$request_id,
                              desired_version = version,
                              attempt = as.integer(attempt),
                              parent_id = cops_or_dash(parent_id, job_id)))
}

#' Retry a terminal-failed update job: resolves the asset fresh, re-runs
#' preflight, and creates a NEW attempt with a NEW request_id linked to
#' the same parent chain.  Never reuses stale endpoint/certificate state.
cops_svc_agent_update_retry <- function(job_id, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  df <- cops_registry_query(con,
    "SELECT * FROM update_jobs WHERE job_id = ?", list(job_id))
  if (!nrow(df)) return(cops_error("not_found", "unknown job"))
  job <- as.list(df[1L, , drop = FALSE])
  if (!(as.character(job$state %||% "") %in% AGENT_UPDATE_TERMINAL) ||
      as.character(job$state) %in% AGENT_UPDATE_SUCCESS) {
    return(cops_error("invalid_state",
                      "only terminal failed jobs can be retried"))
  }
  parent <- cops_or_dash(job$parent_id, job_id)
  prior <- cops_registry_query(con,
    paste0("SELECT COALESCE(MAX(attempt),0) AS m FROM update_jobs ",
           "WHERE parent_id = ? OR job_id = ?"), list(parent, parent))
  cops_svc_agent_update(
    as.character(job$asset_id),
    desired_version = cops_or_dash(job$desired_version, "latest"),
    channel = cops_or_dash(job$channel, "production"),
    actor = actor, parent_id = parent,
    attempt = as.integer(prior$m[1L]) + 1L)
}

#' Start a fleet-wide "Update All" dispatch and return immediately.
#'
#' ONE implementation: the request submits the standardized
#' `agent.update_all` parent job to the jobs engine.  Its handler runs
#' the single fleet plan (cops_update_fleet_plan) and dispatches
#' per-asset update jobs under its group id — the serial per-node
#' preflight loop lives in the engine worker, never on the Shiny event
#' loop or the API thread.  The idempotency key attaches a repeated
#' click to the in-flight sweep instead of forking a second one.
cops_svc_agent_update_all <- function(desired_version = "latest",
                                      channel = "production", actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  # Paused rollout never submits the sweep — the parent job would only
  # run a dispatch loop whose every child short-circuits anyway.
  if (isTRUE(cops_agent_rollout_paused()$paused)) {
    return(list(ok = TRUE, paused = TRUE, dispatched = 0L,
      data = list(state = "PAUSED", dispatched = 0L,
        message = paste0("rollout paused — fleet dispatch not started; ",
                         "in-flight updates continue"))))
  }
  gate <- cops_agent_update_resolve_version(desired_version)
  if (!isTRUE(gate$ok)) {
    return(cops_error("invalid_request",
                      sprintf("%s: %s", gate$error_code, gate$reason),
                      data = list(error_code = gate$error_code)))
  }
  fleet <- cops_agent_fleet()
  if (!is.data.frame(fleet) || !nrow(fleet)) {
    return(cops_error("not_found", "no enrolled agents"))
  }
  res <- cops_job_submit("agent.update_all",
    parameters = list(version = gate$version), actor = actor,
    target = "fleet",
    idempotency_key = cops_job_idem_key("agent.update_all", "fleet",
                                        gate$version))
  if (!isTRUE(res$ok)) {
    return(cops_error("backend_unreachable",
                      cops_or_dash(res$message %||% res$error,
                                   "could not submit the fleet dispatch"),
                      data = list(error_code = "JOB_SUBMIT_FAILED")))
  }
  list(ok = TRUE, duplicate = isTRUE(res$duplicate), data = list(
    desired_version = gate$version, channel = "production",
    group_id = res$job_id, state = "DISPATCHING",
    dispatched = 0L, job_ids = character(0),
    already_current = 0L, in_flight = 0L, skipped = 0L,
    failed = list(),
    message = if (isTRUE(res$duplicate))
      "fleet update already dispatching"
      else "fleet update dispatch started"))
}

#' Fleet Update-All status for UI/API polling — engine parent row plus
#' per-asset update_jobs counts, reads only.  Engine liveness is the job
#' state itself: non-terminal rows are live (a stale running lease is
#' reaped to interrupted by the worker engine, never reclassified here).
#' Legacy `upd-all-*` journal rows from the retired detached-worker path
#' still answer: their "running" rows can only be dead workers — the
#' spawn path no longer exists — so they report INTERRUPTED.
cops_svc_agent_update_all_status <- function(group_id, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  group_id <- cops_or_dash(group_id, "")
  if (!nzchar(group_id)) {
    return(cops_error("invalid_request", "group_id required"))
  }
  jdf <- tryCatch({
    jcon <- cops_job_db()
    on.exit(tryCatch(DBI::dbDisconnect(jcon), error = function(e) NULL))
    DBI::dbGetQuery(jcon, "SELECT * FROM jobs WHERE id = ?",
                    list(group_id))
  }, error = function(e) NULL)
  if (is.null(jdf) || !nrow(jdf)) {
    return(cops_error("not_found", "unknown group_id"))
  }
  jrow <- as.list(jdf[1L, , drop = FALSE])
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con), add = TRUE)
  cdf <- cops_registry_query(con,
    paste0("SELECT state, COUNT(*) AS n FROM update_jobs ",
           "WHERE group_id = ? GROUP BY state"), list(group_id))
  counts <- if (nrow(cdf)) stats::setNames(as.integer(cdf$n),
                                         as.character(cdf$state))
            else stats::setNames(integer(0), character(0))
  jobs_total <- sum(counts)
  jobs_done <- sum(counts[names(counts) %in% AGENT_UPDATE_TERMINAL])
  jobs_failed <- sum(counts[names(counts) %in% c("FAILED", "UNCONFIRMED",
                                               "ROLLED_BACK")])
  is_engine <- identical(tolower(cops_or_dash(jrow$job_type, "")),
                         "agent.update_all")
  if (is_engine) {
    est <- tolower(cops_or_dash(jrow$state, jrow$status))
    state <- if (est %in% COPS_JOB_TERMINAL_STATES) {
      if (est %in% c("completed", "done", "success")) "DONE"
      else if (identical(est, "interrupted")) "INTERRUPTED"
      else "FAILED"
    } else "DISPATCHING"
    return(list(ok = TRUE, data = list(
      group_id = group_id, state = state,
      status = cops_or_dash(jrow$status, ""),
      progress = as.numeric(jrow$progress %||% 0),
      message = cops_or_dash(jrow$message, ""),
      worker_alive = est %in% c("queued", "running", "cancelling"),
      jobs_total = jobs_total, jobs_done = jobs_done,
      jobs_failed = jobs_failed)))
  }
  # Legacy detached-worker row (upd-all-*): the spawn path is gone, so
  # "running" can only mean a dead worker — INTERRUPTED, never live.
  status <- cops_or_dash(jrow$status, "")
  interrupted <- identical(status, "running")
  state <- if (interrupted) "INTERRUPTED"
           else if (identical(status, "done")) "DONE" else "FAILED"
  list(ok = TRUE, data = list(
    group_id = group_id, state = state, status = status,
    progress = as.numeric(jrow$progress %||% 0),
    message = if (interrupted) "dispatch worker exited before completing"
              else cops_or_dash(jrow$message, ""),
    worker_alive = FALSE,
    jobs_total = jobs_total, jobs_done = jobs_done,
    jobs_failed = jobs_failed))
}

#' Fetch a job record — cops-updater /api/job-status first (pip fleet),
#' then the agent's action-status (transition agents still proxying to
#' the old broker).  Same record shape either way.
cops_updater_job_status <- function(asset, request_id, timeout = 8L,
                                    budget_s = NULL) {
  q <- sprintf("request_id=%s",
               utils::URLencode(as.character(request_id)))
  res <- cops_agent_get_first(asset, "/api/job-status", timeout = timeout,
                              query = q, port = cops_updater_port(),
                              budget_s = budget_s)
  if (!isTRUE(res$ok)) {
    res <- cops_agent_get_first(asset, "/api/v1/agent/action-status",
                                timeout = timeout, query = q,
                                budget_s = budget_s)
  }
  res
}

#' The node's install-proven management-edge address, carried in every
#' dispatch so the staged pip fetch pins to a route that is known to
#' answer.  Heartbeat network_facts persist it to assets.network_json —
#' more current than anything on the node (pip-repo.conf/agent.yml can
#' hold a stale edge).  "" when no proven address exists.
cops_agent_edge_ip <- function(asset) {
  raw <- cops_registry_str(asset$network_json %||% "")
  if (!nzchar(raw)) return("")
  facts <- tryCatch(jsonlite::fromJSON(raw, simplifyVector = FALSE),
                    error = function(e) NULL)
  ip <- cops_registry_str(facts$edge_ip %||% facts$mgmt_ip %||% "")
  if (grepl("^\\d+\\.\\d+\\.\\d+\\.\\d+$", ip)) ip else ""
}

#' POST the update action to the cops-updater API (:3837).  Dispatch uses
#' ONE preflight-verified endpoint (tls_server_name + connect_address via
#' --resolve) — no blind fan-out over names the cert may not cover.  The
#' body carries everything the staged pip install needs — a short-TTL
#' repo key, the canonical edge URL, and the install-proven edge address
#' — so the update is reproducible even on nodes whose pip-repo.conf /
#' repo.key are missing or whose agent.yml still holds a stale server.
#' request_id is always the fresh per-attempt job_id — replay protection
#' on the node consumes it once.
cops_agent_dispatch_update <- function(asset, job_id, desired_version,
                                       channel, endpoint = NULL,
                                       clean = FALSE, profile = "") {
  ep <- endpoint
  if (is.null(ep)) {
    pf <- cops_agent_update_preflight(asset, desired_version)
    if (!isTRUE(pf$ok)) {
      return(list(ok = FALSE, message = pf$message,
                  error_code = pf$error_code))
    }
    ep <- pf$endpoint
  }
  url <- sprintf("%s/api/update-agent", sub("/+$", "", ep$url))
  # A fresh short-TTL repo key rides inside the request — the updater
  # stages it for the pip download, so the package fetch always has a
  # credential even when the node's on-disk key is absent or revoked.
  repo_key <- tryCatch(
    cops_repo_key_create(note = sprintf("update %s", job_id),
                         created_by = "agent-update",
                         ttl_sec = 3600L)$key,
    error = function(e) "")
  body <- jsonlite::toJSON(c(list(
    operation = "agent.update",
    request_id = job_id,
    target = asset$agent_id %||% asset$asset_id,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 300,
    desired_version = desired_version,
    channel = channel,
    server = cops_or_dash(tryCatch(cops_mgmt_edge(),
                                   error = function(e) ""), ""),
    repo_key = repo_key,
    # Proven-path pin: the staged pip fetch dials the recorded index
    # through this address — a stale pip-repo.conf/agent.yml edge can
    # never strand the package download (PACKAGE_NOT_FOUND class).
    edge_ip = cops_agent_edge_ip(asset)),
    # clean = reprovision (uninstall + state purge + fresh install);
    # profile lands via `setup <profile>` post-install.
    if (isTRUE(clean)) list(clean = TRUE) else list(),
    if (nzchar(cops_or_dash(profile, ""))) list(profile = profile)
      else list()), auto_unbox = TRUE)
  tls <- cops_agent_tls(asset)
  res <- cops_curl_post_json(url, cops_exporter_token(),
                             as.character(body), raw = TRUE,
                             ca = tls$ca, cert = tls$cert, key = tls$key,
                             resolve = ep$resolve)
  data <- if (is.list(res$output)) res$output$data %||% list() else list()
  if (isTRUE(res$ok) && isTRUE(data$accepted)) {
    return(list(ok = TRUE, request_id = data$request_id %||% job_id,
                message = "", route = ep$connect_address,
                tls_server_name = ep$tls_server_name,
                error_code = NA_character_))
  }
  if (is.list(res$output)) {
    msg <- cops_or_dash(res$output$error$message %||% res$output$message,
                        "agent refused update")
    c <- cops_agent_update_classify_api(msg)
    return(list(ok = FALSE, message = c$message, error_code = c$code,
                raw = msg))
  }
  c <- cops_agent_update_classify(res$output, "updater")
  list(ok = FALSE, message = c$message, error_code = c$code, raw = c$raw)
}

#' Dispatch an ``updater.update`` op to a node's cops-updater
#' (/api/update-updater -> staged ``cops-updater==version`` self-update).
#'
#' The updater package never rides the agent.update job table: the
#' update_jobs completion contract verifies ``installed_version`` from
#' agent heartbeats, which describes cops-agent only — an updater job
#' would falsely fail VERSION_MISMATCH.  The node-side job record
#' ($JOBS/<request_id>.json, polled via /api/job-status) plus
#' /api/version is the truth for the updater package; this function
#' returns the request_id the caller polls.
cops_svc_updater_update <- function(asset_id, desired_version = "latest",
                                    channel = "production", actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return(cops_error("not_found", "unknown asset"))
  gate <- cops_agent_update_resolve_version(desired_version)
  if (!isTRUE(gate$ok)) {
    return(cops_error("invalid_request",
                      sprintf("%s: %s", gate$error_code, gate$reason),
                      data = list(error_code = gate$error_code)))
  }
  version <- gate$version
  pf <- cops_agent_update_preflight(asset, version)
  if (!isTRUE(pf$ok)) {
    return(cops_error("preflight_failed",
                      sprintf("%s: %s", pf$error_code, pf$message),
                      data = list(error_code = pf$error_code)))
  }
  # Same rule as agent.update: never short-circuit on the reported
  # version — the node-side stager is authoritative for install
  # health (healthy -> ALREADY_CURRENT, corrupt -> REPAIRING).
  uver <- cops_or_dash(pf$preflight$updater_version, "")
  ep <- pf$endpoint
  url <- sprintf("%s/api/update-updater", sub("/+$", "", ep$url))
  request_id <- sprintf("upd-self-%s-%d",
                        substr(asset$asset_id, 1, 8),
                        as.integer(Sys.time()))
  repo_key <- tryCatch(
    cops_repo_key_create(note = sprintf("updater-update %s", request_id),
                         created_by = "agent-update",
                         ttl_sec = 3600L)$key,
    error = function(e) "")
  body <- jsonlite::toJSON(list(
    operation = "updater.update",
    request_id = request_id,
    target = asset$agent_id %||% asset$asset_id,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 300,
    desired_version = version,
    channel = channel,
    server = cops_or_dash(tryCatch(cops_mgmt_edge(),
                                   error = function(e) ""), ""),
    repo_key = repo_key,
    edge_ip = cops_agent_edge_ip(asset)), auto_unbox = TRUE)
  tls <- cops_agent_tls(asset)
  res <- cops_curl_post_json(url, cops_exporter_token(),
                             as.character(body), raw = TRUE,
                             ca = tls$ca, cert = tls$cert, key = tls$key,
                             resolve = ep$resolve)
  data <- if (is.list(res$output)) res$output$data %||% list() else list()
  if (isTRUE(res$ok) && isTRUE(data$accepted)) {
    return(list(ok = TRUE, data = list(
      asset_id = asset_id, request_id = data$request_id %||% request_id,
      desired_version = version, state = "DISPATCHED",
      previous_updater_version = uver,
      route = ep$connect_address, tls_server_name = ep$tls_server_name)))
  }
  if (is.list(res$output)) {
    msg <- cops_or_dash(res$output$error$message %||% res$output$message,
                        "updater refused self-update")
    c <- cops_agent_update_classify_api(msg)
    return(cops_error("backend_unreachable",
                      sprintf("%s: %s", c$code, c$message),
                      data = list(error_code = c$code)))
  }
  c <- cops_agent_update_classify(res$output, "updater")
  cops_error("backend_unreachable",
             sprintf("%s: %s", c$code, c$message),
             data = list(error_code = c$code))
}

#' Verify a dispatched updater.update on the node: the updater's own
#' job record (state) plus /api/version (running build == desired).
#' The updater restarts itself inside its transient unit, so a brief
#' connection gap during RESTARTING is expected — callers retry.
cops_svc_updater_update_status <- function(asset, request_id,
                                           desired_version) {
  pj <- cops_updater_job_status(asset, request_id)
  job <- if (isTRUE(pj$ok))
    pj$output$job %||% pj$output$data$job %||% NULL else NULL
  ver <- cops_agent_get_first(asset, "/api/version",
                              port = cops_updater_port(), timeout = 8L)
  running <- if (isTRUE(ver$ok)) cops_or_dash(
    ver$output$version %||% ver$output$data$version, "") else ""
  list(ok = TRUE, data = list(
    request_id = request_id,
    job_state = cops_or_dash(job$state %||% job$stage, ""),
    job_detail = cops_or_dash(job$detail, ""),
    updater_version = running,
    completed = nzchar(running) &&
      cops_agent_version_eq(running, desired_version)))
}

#' Remotely change an agent's profile: POST /api/agent/set-profile
#' on cops-updater -> `cops-agent setup <profile>` + agent restart.  The profile is
#' validated against the agent-side allowlist; 'auto' re-resolves at the
#' agent on restart.
#' Single-asset profile set — delegates to the batch engine so desired
#' state lands on the registry FIRST (survives an unreachable agent; the
#' profile_jobs reconcile tick completes it from heartbeats) and every
#' per-row pick is audited + tracked like a batch dispatch.
#' `pending`/`pending_code` in data mark the persisted-desired /
#' offline-dispatch case so callers can say "saved, will apply".
cops_svc_agent_set_profile <- function(asset_id, profile, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.profile.manage %||%
                             "agent.profile.manage") &&
      !cops_is_permitted(actor, COPS_PERMISSIONS$agent.manage %||%
                             "agent.manage")) {
    return(cops_error("forbidden",
                    "Permission denied: agent.profile.manage"))
  }
  # Canonical key at the write boundary — compute/rack-pdu aliases
  # normalize; unknown tokens are PROFILE_INVALID, never dispatched.
  # Retired classifications (vm-guest/hypervisor/generic) normalize to
  # "auto" — but a caller asking for a retired profile never meant
  # "clear the override": reject explicitly instead of folding.
  raw_tok <- tolower(trimws(cops_or_dash(profile, "")))
  if (nzchar(raw_tok) && exists("COPS_PROFILE_RETIRED") &&
      (raw_tok %in% COPS_PROFILE_RETIRED ||
       identical(cops_profile_normalize(raw_tok), "auto") &&
       !identical(raw_tok, "auto")))
    return(cops_error("invalid_request",
      sprintf("profile '%s' is retired — profiles are operational roles only; virtualization is discovered, not assigned", raw_tok)))
  profile <- cops_profile_normalize(profile)
  res <- cops_svc_agent_profile_batch(asset_id, profile, actor = actor)
  if (!isTRUE(res$ok)) return(res)
  d <- res$data
  aid <- names(c(d$dispatched, d$skipped, d$failed))[1L]
  if (is.null(aid))
    return(cops_error("not_found", "no such asset/agent"))
  if (aid %in% names(d$skipped))
    return(cops_error("invalid_request",
                      sprintf("asset %s has no enrolled agent", aid)))
  # failed[] mixes hard lookup misses (nothing persisted) with dispatch
  # failures where desired state DID land — only the latter is "pending".
  fcode <- d$failed[[aid]] %||% ""
  if (aid %in% names(d$failed) && identical(fcode, "not_found"))
    return(cops_error("not_found", "no such asset/agent"))
  list(ok = TRUE, data = list(
    asset_id = aid, profile = profile,
    job_id = d$dispatched[[aid]] %||% NULL,
    pending = aid %in% names(d$failed),
    pending_code = fcode))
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
  # A profile assignment is a clean reprovision on the node: the updater
  # uninstalls the package, purges runtime state (agent_id + /etc config
  # survive), reinstalls this exact version, then `setup <profile>`
  # locks the role.  desired_version gives the node its reinstall target —
  # the fleet's desired release, else the version it currently runs.
  ver <- cops_registry_str(asset$desired_version %||% "")
  if (!nzchar(ver) || identical(ver, "latest"))
    ver <- cops_registry_str(asset$installed_version %||% "")
  if (!nzchar(ver))
    ver <- cops_registry_str(asset$agent_version %||% "")
  repo_key <- tryCatch(
    cops_repo_key_create(note = sprintf("profile %s", job_id),
                         created_by = "agent-profile",
                         ttl_sec = 3600L)$key,
    error = function(e) "")
  body <- jsonlite::toJSON(list(
    operation = "agent.set_profile",
    request_id = job_id,
    target = asset$agent_id %||% asset$asset_id,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 300,
    profile = profile,
    clean = TRUE,
    desired_version = ver,
    server = cops_or_dash(tryCatch(cops_mgmt_edge(),
                                   error = function(e) ""), ""),
    repo_key = repo_key,
    edge_ip = cops_agent_edge_ip(asset)), auto_unbox = TRUE)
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

# --- Batch / desired-state profile management --------------------------------

#' PROFILE_* job lifecycle (visible per-asset stages).
COPS_PROFILE_JOB_ACTIVE <- c("PROFILE_QUEUED", "PROFILE_DISPATCHING",
                             "PROFILE_APPLYING", "PROFILE_VERIFYING",
                             "PROFILE_HEARTBEAT_WAIT")
COPS_PROFILE_JOB_TERMINAL <- c("PROFILE_COMPLETED", "PROFILE_FAILED")

#' Journal/update a profile_jobs row.
cops_profile_job_write <- function(job_id, ..., con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  fields <- list(...)
  existing <- cops_registry_query(con,
    "SELECT job_id FROM profile_jobs WHERE job_id = ?", list(job_id))
  fields$job_id <- job_id
  if (!nrow(existing)) {
    fields$created_at <- cops_registry_now()
    cols <- names(fields)
    cops_registry_exec(con, sprintf(
      "INSERT INTO profile_jobs (%s) VALUES (%s)",
      paste(cols, collapse = ", "),
      paste(rep("?", length(cols)), collapse = ", ")),
      lapply(cols, function(k) as.character(fields[[k]] %||% "")))
    # New profile job = open sweep work — arm the fast-cycle flag.
    tryCatch(if (exists("cops_update_sweep_flag_arm"))
      cops_update_sweep_flag_arm(), error = function(e) NULL)
  } else {
    cols <- names(fields)
    vals <- lapply(cols, function(k) as.character(fields[[k]] %||% ""))
    sets <- paste(sprintf("%s = ?", cols), collapse = ", ")
    cops_registry_exec(con, sprintf(
      "UPDATE profile_jobs SET %s WHERE job_id = ?", sets),
      c(vals, list(job_id)))
  }
  invisible(job_id)
}

cops_profile_job_state <- function(job_id, state, detail = "", con = NULL) {
  fields <- list(state = state)
  if (nzchar(detail)) fields$detail <- detail
  if (state %in% COPS_PROFILE_JOB_TERMINAL)
    fields$finished_at <- cops_registry_now()
  do.call(cops_profile_job_write, c(list(job_id = job_id, con = con), fields))
}

#' Batch desired-profile assignment (checkbox toolbar) — per-asset results,
#' never all-or-nothing: each asset gets its own profile_jobs row and
#' set-profile dispatch; a dead/offline node fails only itself.
#'
#' Desired state lands on the registry FIRST (desired_profile +
#' profile_mode), then the agent is asked to apply.  "auto" clears the
#' manual lock — the agent re-detects and the heartbeat reports the
#' effective value.
cops_svc_agent_profile_batch <- function(asset_ids, profile, actor = "",
                                         dispatch = TRUE) {
  permitted <- cops_is_permitted(
    actor, COPS_PERMISSIONS$agent.profile.manage %||% "agent.profile.manage") ||
    cops_is_permitted(actor, COPS_PERMISSIONS$agent.manage %||% "agent.manage")
  if (!permitted)
    return(cops_error("forbidden", "Permission denied: agent.profile.manage"))
  profile <- tolower(trimws(cops_or_dash(profile, "")))
  valid <- if (exists("COPS_AGENT_PROFILES")) COPS_AGENT_PROFILES else
    c("auto", "gpu", "cpu", "smp",
      "cluster-head", "cluster-login", "management", "controller",
      "dtn", "storage", "oob")
  if (!nzchar(profile) || !(profile %in% valid))
    return(cops_error("invalid_request",
                      sprintf("unknown profile '%s'", profile)))
  asset_ids <- unique(as.character(asset_ids %||% character(0)))
  asset_ids <- asset_ids[nzchar(asset_ids)]
  if (!length(asset_ids))
    return(cops_error("invalid_request", "no assets selected"))

  group_id <- sprintf("prof-batch-%s-%d",
    substr(cops_registry_sha256(paste(actor, profile, Sys.time())), 1, 8),
    as.integer(Sys.time()))
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  dispatched <- list(); skipped <- list(); failed <- list()
  mode <- if (identical(profile, "auto")) "auto" else "locked"
  for (aid in asset_ids) {
    asset <- cops_registry_get_asset(aid, con)
    if (is.null(asset)) {
      hit <- cops_registry_alias_lookup(aid, con)
      if (!is.null(hit)) asset <- cops_registry_get_asset(hit$asset_id, con)
    }
    if (is.null(asset)) { failed[[aid]] <- "not_found"; next }
    aid <- asset$asset_id
    if (!nzchar(cops_registry_str(asset$agent_id))) {
      skipped[[aid]] <- "no_agent"; next
    }
    jid <- sprintf("prof-%s", substr(cops_registry_sha256(
      paste(group_id, aid)), 1L, 16L))
    # Desired state first — survives an unreachable agent; the reconcile
    # tick retries verification from heartbeats.  profile_mode stays
    # agent-reported (heartbeat-owned): desired_profile carries intent.
    cops_registry_upsert_asset(list(
      asset_id = aid, desired_profile = profile), con)
    cops_profile_job_write(jid, asset_id = aid, requested_by = actor,
      desired_profile = profile, profile_mode = mode,
      group_id = group_id, state = "PROFILE_QUEUED", con = con)
    tryCatch(cops_auth_audit_log("profile_desired_changed",
      actor = actor, result = "ok",
      metadata = list(
        asset_id = aid, desired_profile = profile, mode = mode,
        group_id = group_id)),
      error = function(e) NULL)
    if (!isTRUE(dispatch)) { dispatched[[aid]] <- jid; next }
    cops_profile_job_state(jid, "PROFILE_DISPATCHING", con = con)
    d <- tryCatch(cops_agent_dispatch_set_profile(asset, profile),
                  error = function(e) list(ok = FALSE,
                                           message = conditionMessage(e)))
    if (isTRUE(d$ok)) {
      cops_profile_job_write(jid, state = "PROFILE_APPLYING",
        request_id = d$request_id, dispatched_at = cops_registry_now(),
        con = con)
      dispatched[[aid]] <- jid
    } else {
      msg <- cops_or_dash(d$message, "dispatch failed")
      code <- if (grepl("unreach|refused|timeout|offline|route", msg,
                        ignore.case = TRUE)) "AGENT_OFFLINE"
              else "PROFILE_APPLY_FAILED"
      cops_profile_job_state(jid, "PROFILE_FAILED",
        detail = sprintf("%s: %s", code, msg), con = con)
      failed[[aid]] <- code
      tryCatch(cops_auth_audit_log("profile_apply_failed",
        actor = actor, result = "failed",
        metadata = list(
          asset_id = aid, profile = profile, code = code,
          detail = msg)), error = function(e) NULL)
    }
  }
  tryCatch(cops_auth_audit_log("profile_batch_requested",
    actor = actor, result = "ok",
    metadata = list(
      group_id = group_id, profile = profile,
      assets = length(asset_ids), dispatched = length(dispatched),
      failed = length(failed))),
    error = function(e) NULL)
  list(ok = TRUE, data = list(group_id = group_id, profile = profile,
    dispatched = dispatched, skipped = skipped, failed = failed))
}

#' Mirror a profile_jobs transition into the jobs table so engine child
#' rows (written by the profile.batch handler with the same prof-* id)
#' reflect heartbeat-verified state, then refresh the engine parent.
#' Never fails the caller.
cops_profile_job_journal_mirror <- function(job_id, state, detail = "",
                                            group_id = "") {
  tryCatch({
    if (!exists("cops_job_journal_write")) return(invisible(FALSE))
    status <- switch(as.character(state),
      PROFILE_COMPLETED = "done",
      PROFILE_FAILED    = "failed",
      PROFILE_QUEUED    = "queued",
      "running")
    prog <- switch(as.character(state),
      PROFILE_COMPLETED = 1, PROFILE_FAILED = 1,
      PROFILE_VERIFYING = 0.9, PROFILE_HEARTBEAT_WAIT = 0.8,
      PROFILE_APPLYING = 0.5, PROFILE_DISPATCHING = 0.2, 0.1)
    cops_job_journal_write(list(
      id = as.character(job_id), job_id = as.character(job_id),
      parent_job_id = cops_or_dash(group_id, ""),
      type = "agent", command = "PROFILE APPLY",
      status = status, progress = prog,
      message = cops_or_dash(detail, tolower(state)),
      finished_at = if (state %in% COPS_PROFILE_JOB_TERMINAL) Sys.time()
                    else NULL))
    if (exists("cops_jobs_parent_refresh", mode = "function") &&
        nzchar(cops_or_dash(group_id, ""))) {
      jcon <- tryCatch(cops_job_db(), error = function(e) NULL)
      if (!is.null(jcon)) {
        tryCatch(cops_jobs_parent_refresh(jcon, group_id),
                 error = function(e) NULL)
        tryCatch(DBI::dbDisconnect(jcon), error = function(e) NULL)
      }
    }
  }, error = function(e) {
    message(sprintf("[jobs] profile-journal mirror failed for %s (%s): %s",
                    as.character(job_id), as.character(state),
                    conditionMessage(e)))
  })
  invisible(TRUE)
}

#' Rebuild journal-mirror rows in `jobs` for every profile_jobs child of
#' one batch group — the self-heal behind parent-refresh recovery when a
#' terminal-record purge removed mirror rows under a live parent.  The
#' profile_jobs ledger is authoritative; INSERT OR REPLACE keyed on
#' job_id makes replay idempotent.  Returns children present.
cops_profile_job_journal_sync <- function(jcon, group_id) {
  if (is.null(jcon) || !inherits(jcon, "SQLiteConnection")) return(0L)
  group_id <- cops_or_dash(group_id, "")
  if (!nzchar(group_id)) return(0L)
  rcon <- cops_registry_db(); cops_registry_init(rcon)
  on.exit(cops_registry_close(rcon))
  rows <- tryCatch(cops_registry_query(rcon,
    "SELECT job_id, asset_id, requested_by, desired_profile, state,
            detail, created_at, finished_at
     FROM profile_jobs WHERE group_id = ?", list(group_id)),
    error = function(e) NULL)
  if (is.null(rows) || !nrow(rows)) return(0L)
  for (i in seq_len(nrow(rows))) {
    st <- as.character(rows$state[i])
    status <- switch(st,
      PROFILE_COMPLETED = "done", PROFILE_FAILED = "failed",
      PROFILE_QUEUED = "queued", "running")
    prog <- switch(st,
      PROFILE_COMPLETED = 1, PROFILE_FAILED = 1,
      PROFILE_VERIFYING = 0.9, PROFILE_HEARTBEAT_WAIT = 0.8,
      PROFILE_APPLYING = 0.5, PROFILE_DISPATCHING = 0.2, 0.1)
    tryCatch(cops_job_row_write(jcon, list(
      id = as.character(rows$job_id[i]),
      job_id = as.character(rows$job_id[i]),
      parent_job_id = group_id,
      type = "agent", target = as.character(rows$asset_id[i]),
      command = sprintf("PROFILE -> %s",
                        cops_or_dash(rows$desired_profile[i], "")),
      actor = cops_or_dash(rows$requested_by[i], ""),
      status = status, progress = prog,
      message = cops_or_dash(rows$detail[i], tolower(st)),
      started_at = rows$created_at[i],
      finished_at = if (st %in% COPS_PROFILE_JOB_TERMINAL)
        rows$finished_at[i] else NULL)),
      error = function(e) NULL)
  }
  nrow(rows)
}

#' Reconcile open PROFILE_* jobs against heartbeat-reported effective
#' state — runs on the rollout tick so a batch cannot sit APPLYING forever.
#' Completion is the agent's reported effective profile matching desired
#' (auto completes when the agent reports profile_mode=auto).
cops_agent_profile_jobs_reconcile <- function(max_assets = 200L,
                                              budget_s = 60L) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  open <- tryCatch(cops_registry_query(con, sprintf(
    paste0("SELECT * FROM profile_jobs WHERE state IN (%s) ",
           "ORDER BY created_at"),
    paste(sprintf("'%s'", COPS_PROFILE_JOB_ACTIVE), collapse = ","))),
    error = function(e) NULL)
  tryCatch(cops_update_sweep_flag_sync(con), error = function(e) NULL)
  if (is.null(open) || !nrow(open)) return(invisible(0L))
  started <- Sys.time(); done <- 0L
  for (i in seq_len(nrow(open))) {
    if (done >= max_assets ||
        as.numeric(difftime(Sys.time(), started, units = "secs")) > budget_s)
      break
    j <- as.list(open[i, , drop = FALSE])
    asset <- cops_registry_get_asset(j$asset_id, con)
    if (is.null(asset)) next
    desired <- cops_registry_str(j$desired_profile)
    eff <- cops_registry_str(asset$profile)
    pm <- cops_registry_str(asset$profile_mode)
    # dispatched_at is NA for jobs that never reached dispatch — %||%
    # coalesces NULL only, so fall back to created_at on an NA stamp or
    # age_s stays 0 and the job can never age out.
    applied_at <- suppressWarnings(as.POSIXct(
      cops_registry_str(j$dispatched_at),
      format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
    if (is.na(applied_at))
      applied_at <- suppressWarnings(as.POSIXct(
        cops_registry_str(j$created_at),
        format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
    age_s <- if (is.na(applied_at)) 0 else
      as.numeric(difftime(Sys.time(), applied_at, units = "secs"))
    complete <- if (identical(desired, "auto"))
      identical(pm, "auto")
    else identical(eff, desired)
    if (complete) {
      cops_profile_job_state(j$job_id, "PROFILE_COMPLETED",
        detail = sprintf("effective %s", eff), con = con)
      cops_profile_job_journal_mirror(j$job_id, "PROFILE_COMPLETED",
        sprintf("effective %s", eff), cops_registry_str(j$group_id))
      tryCatch(cops_auth_audit_log("profile_apply_success",
        actor = "profile-reconcile", result = "ok",
        metadata = list(
          asset_id = asset$asset_id, profile = desired)), error = function(e) NULL)
    } else if (age_s > 900) {
      cops_profile_job_state(j$job_id, "PROFILE_FAILED",
        detail = sprintf("PROFILE_VERIFY_FAILED: effective %s != %s",
                         cops_or_dash(eff, "?"), desired), con = con)
      cops_profile_job_journal_mirror(j$job_id, "PROFILE_FAILED",
        sprintf("PROFILE_VERIFY_FAILED: effective %s != %s",
                cops_or_dash(eff, "?"), desired),
        cops_registry_str(j$group_id))
      tryCatch(cops_auth_audit_log("profile_apply_failed",
        actor = "profile-reconcile", result = "failed",
        metadata = list(
          asset_id = asset$asset_id, profile = desired,
          code = "PROFILE_VERIFY_FAILED")),
        error = function(e) NULL)
    } else {
      # VERIFYING once a post-dispatch heartbeat arrived (agent alive and
      # applying); HEARTBEAT_WAIT while nothing new has reported in.
      seen <- suppressWarnings(as.POSIXct(
        cops_registry_str(asset$last_seen),
        format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
      post_dispatch <- !is.na(seen) && !is.na(applied_at) && seen > applied_at
      new_state <- if (post_dispatch) "PROFILE_VERIFYING"
                   else "PROFILE_HEARTBEAT_WAIT"
      cops_profile_job_state(j$job_id, new_state, con = con)
      cops_profile_job_journal_mirror(j$job_id, new_state,
        "", cops_registry_str(j$group_id))
    }
    done <- done + 1L
  }
  invisible(done)
}
#' Verify an update job: reconnect + expected version + health + a FRESH
#' post-dispatch heartbeat carrying the desired version.  Heartbeat is
#' the final evidence — a pre-update beat never counts.  A disappeared
#' agent is UNCONFIRMED, never SUCCESS.
cops_agent_verify_update <- function(asset_id, job_id,
                                     expected_version = NULL,
                                     max_wait_s = 300L,
                                     poll_s = 10L) {
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return("FAILED")
  if (!length(cops_agent_route_candidates(asset))) {
    cops_agent_update_job_state(job_id, "FAILED", "no agent route",
                                error_code = "AGENT_UNAVAILABLE")
    return("FAILED")
  }
  job_row <- tryCatch({
    con0 <- cops_registry_db(); cops_registry_init(con0)
    r <- cops_registry_query(con0,
      "SELECT dispatched_at, created_at FROM update_jobs WHERE job_id = ?",
      list(job_id))
    cops_registry_close(con0)
    r
  }, error = function(e) data.frame())
  dispatched_at <- suppressWarnings(as.POSIXct(
    cops_or_dash(job_row$dispatched_at[1L] %||% job_row$created_at[1L],
                 ""), format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
  deadline <- Sys.time() + max_wait_s
  cops_agent_update_job_state(job_id, "VERIFYING")
  last_version <- ""
  saw_agent <- FALSE
  while (Sys.time() < deadline) {
    ver <- cops_agent_get_first(asset, "/api/v1/agent/version",
                                timeout = 10L)
    if (isTRUE(ver$ok)) {
      saw_agent <- TRUE
      v <- as.character(ver$output$version %||% "")
      last_version <- v
      health <- cops_agent_get_first(asset, "/api/v1/agent/health",
                                     timeout = 10L)
      healthy <- isTRUE(health$ok) &&
        identical(health$output$status %||% "", "ok")
      version_ok <- is.null(expected_version) ||
        identical(as.character(v), as.character(expected_version))
      # Final evidence: a heartbeat AFTER dispatch reporting the desired
      # version — never a stale pre-update beat.
      fresh <- tryCatch(cops_registry_get_asset(asset_id),
                        error = function(e) NULL)
      fv <- cops_registry_str(fresh$installed_version %||% "")
      fts <- suppressWarnings(as.numeric(as.POSIXct(
        as.character(fresh$last_seen %||% ""), tz = "UTC")))
      beat_ok <- !is.na(fts) && !is.na(dispatched_at) &&
        fts > as.numeric(dispatched_at) &&
        (is.null(expected_version) ||
         cops_agent_version_eq(fv, expected_version))
      if (healthy && version_ok && beat_ok) {
        cops_agent_update_job_state(job_id, "COMPLETED",
          sprintf("version=%s health=ok heartbeat=fresh", v))
        cops_registry_upsert_asset(list(
          asset_id = asset_id,
          installed_version = cops_registry_str(v)))
        return("COMPLETED")
      }
      if (healthy && version_ok) {
        cops_agent_update_job_state(job_id, "HEARTBEAT_WAITING",
          "version/health verified; waiting for post-update heartbeat")
      }
    }
    Sys.sleep(poll_s)
  }
  code <- if (!saw_agent) "AGENT_UNAVAILABLE"
    else if (!nzchar(last_version) ||
             (!is.null(expected_version) &&
              !identical(last_version, as.character(expected_version))))
      "VERSION_MISMATCH"
    else "HEARTBEAT_TIMEOUT"
  cops_agent_update_job_state(job_id, "UNCONFIRMED",
    sprintf("agent did not verify within %ds (last version=%s)",
            max_wait_s, cops_or_dash(last_version, "?")),
    error_code = code)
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
#'
#' `interactive = TRUE` bounds the reconcile for serving processes (the
#' Shiny event loop, API handlers): heartbeat/registry evidence is
#' evaluated BEFORE any agent HTTP, probes use short timeouts under a
#' wall-clock budget, and an asset whose probe round produced zero
#' contact cools off so repeated polls serve registry state instead of
#' stacking connect timeouts while the agent is mid-reinstall.
#' The daemon sweep keeps the unbounded defaults — it is the
#' authoritative reconciler; interactive calls are only ever a
#' freshness accelerator.
cops_agent_update_jobs_refresh <- function(asset, con = NULL,
                                           interactive = FALSE) {
  if (is.null(asset)) return(invisible(FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  jobs <- cops_agent_update_jobs(asset$asset_id, con = con)
  if (!is.data.frame(jobs) || !nrow(jobs)) return(invisible(FALSE))
  open <- jobs[!jobs$state %in% AGENT_UPDATE_TERMINAL, , drop = FALSE]
  if (!nrow(open)) return(invisible(FALSE))
  now <- Sys.time()
  probe_timeout <- if (isTRUE(interactive)) 3L else 8L
  probe_deadline <- if (isTRUE(interactive))
    as.numeric(now) + COPS_AGENT_PROBE_BUDGET_S else Inf
  cooling <- isTRUE(interactive) &&
    cops_agent_probe_cooling(asset$asset_id)
  attempted <- FALSE; contacted <- FALSE
  parse_ts <- function(x) {
    t <- suppressWarnings(as.POSIXct(x, format = "%Y-%m-%dT%H:%M:%OSZ",
                                     tz = "UTC"))
    if (is.na(t)) t <- suppressWarnings(as.POSIXct(
      x, format = "%Y-%m-%d %H:%M:%OS", tz = "UTC"))
    t
  }
  for (i in seq_len(nrow(open))) {
    job <- as.list(open[i, , drop = FALSE])
    # dispatched_at is NA for jobs wedged pre-dispatch (PREFLIGHT killed
    # mid-flight) — %||% only coalesces NULL, so an NA here must fall
    # back to created_at explicitly or age stays Inf and no timeout
    # branch can ever fire.
    dispatched_at <- parse_ts(job$dispatched_at %||% NA)
    if (is.na(dispatched_at))
      dispatched_at <- parse_ts(job$created_at %||% NA)
    age <- if (is.na(dispatched_at)) Inf else
      as.numeric(difftime(now, dispatched_at, units = "secs"))
    # Heartbeat evidence is authoritative and needs no agent API at all.
    # SUCCESS requires a beat AFTER dispatch carrying the exact desired
    # version — a stale pre-update beat never counts, and "latest" no
    # longer reaches here (versions are resolved before dispatch).
    want <- cops_registry_str(job$desired_version %||% "")
    iv <- cops_registry_str(asset$installed_version %||% "")
    ls_ts <- parse_ts(asset$last_seen %||% NA)
    beat_after_dispatch <- !is.na(ls_ts) && !is.na(dispatched_at) &&
      as.numeric(difftime(ls_ts, dispatched_at, units = "secs")) > -30
    up <- suppressWarnings(as.numeric(asset$agent_uptime_s %||% NA))
    restarted <- is.finite(up) && is.finite(age) && up < max(age - 15, 0)
    version_match <- !is.na(want) && nzchar(want) &&
      !is.na(iv) && cops_agent_version_eq(iv, want)
    if (beat_after_dispatch && version_match) {
      cops_agent_update_job_state(job$job_id, "COMPLETED",
        sprintf("heartbeat verified version=%s", iv), con = con)
      next
    }
    # Evidence did not settle the job — only now is agent HTTP worth
    # paying for.  Interactive callers probe within the remaining budget;
    # a cooling asset and an exhausted budget both degrade to the
    # registry-evidence branches below, never to fabricated states.
    probing <- !cooling && as.numeric(Sys.time()) < probe_deadline
    res <- if (probing) {
      attempted <- TRUE
      cops_updater_job_status(asset, job$job_id,
        timeout = probe_timeout,
        budget_s = if (isTRUE(interactive))
          max(0, probe_deadline - as.numeric(Sys.time())) else NULL)
    } else list(ok = FALSE)
    contacted <- contacted || isTRUE(res$ok)
    # Updater envelope is {ok, data:{job}}; the legacy action-status
    # endpoint returned {ok, job} — accept either nesting.
    pj <- if (isTRUE(res$ok))
      res$output$job %||% res$output$data$job %||% NULL else NULL
    if (is.null(pj)) {
      # No updater record.  Two causes: the job never reached the node, or
      # the updater restarted mid-flight and the transient unit's record
      # was not written.  Verify the agent's own API answer and heartbeat
      # evidence before deciding anything.
      ver <- if (probing)
        cops_agent_get_first(asset, "/api/v1/agent/version",
                             timeout = probe_timeout) else list(ok = FALSE)
      health <- if (probing)
        cops_agent_get_first(asset, "/api/v1/agent/health",
                             timeout = probe_timeout) else list(ok = FALSE)
      contacted <- contacted || isTRUE(ver$ok) || isTRUE(health$ok)
      agent_up <- isTRUE(ver$ok) && isTRUE(health$ok)
      if (agent_up) {
        v <- as.character(ver$output$version %||%
                          ver$output$data$version %||% "")
        # API-visible exact-version proof still needs the fresh heartbeat
        # (top of loop) — an old-but-healthy agent is never success.
        if (beat_after_dispatch && version_match) {
          cops_agent_update_job_state(job$job_id, "COMPLETED",
            sprintf("version=%s health=ok heartbeat=fresh", v), con = con)
          cops_registry_upsert_asset(list(
            asset_id = asset$asset_id,
            installed_version = cops_registry_str(v)), con = con)
          next
        }
      }
      # Wait-for-heartbeat policy — an updater-less job is never timed
      # out on the API poll alone:
      #   * agent still beating the OLD version past grace: the update
      #     either never started or finished without taking -> FAILED.
      #   * agent fully dark since dispatch: mid pip install or dead —
      #     keep waiting until the beat gap exceeds the offline threshold.
      if (beat_after_dispatch) {
        still_old <- !is.na(iv) && nzchar(iv) &&
          !cops_agent_version_eq(iv, want)
        if (still_old && ((restarted && age > 180) ||
                          (is.finite(age) && age > 900))) {
          cops_agent_update_job_state(job$job_id, "FAILED",
            sprintf(paste0("agent still reports version=%s after update ",
                           "attempt; no updater job record"), iv),
            con = con, error_code = "VERSION_MISMATCH")
        }
      } else if (is.finite(age) && age > 900) {
        offline <- as.numeric(cops_site()$agent_offline_sec %||% 7200)
        dark <- if (is.na(ls_ts)) Inf else
          as.numeric(difftime(now, ls_ts, units = "secs"))
        if (dark > offline) {
          cops_agent_update_job_state(job$job_id, "UNCONFIRMED",
            "no updater record and no heartbeat since dispatch",
            con = con, error_code = "AGENT_UNAVAILABLE")
        }
      }
      next
    }
    st <- as.character(pj$state %||% "")
    if (st == "queued") {
      cops_agent_update_job_state(job$job_id, "ACCEPTED", "", con = con)
    } else if (st == "running") {
      # The staged updater persists its G2 stage verbatim — map it onto
      # the lifecycle so the UI shows real progress (REPAIRING is the
      # corrupt-install branch of INSTALLING, surfaced honestly).
      pjd <- substr(as.character(pj$detail %||% ""), 1, 200)
      pst <- toupper(as.character(pj$stage %||% ""))
      phase <- switch(pst,
        STAGING = "DOWNLOADING",
        PACKAGE_VALIDATING = "DOWNLOADING",
        EXISTING_INSTALL_CHECK = "DOWNLOADING",
        CLEAN_REMOVING = "INSTALLING",
        ALREADY_CURRENT = "VERIFYING",
        INSTALLING = "INSTALLING",
        REPAIRING = "INSTALLING",
        IMPORT_VERIFYING = "VERIFYING",
        DISTINFO_RECONCILING = "INSTALLING",
        PROFILE_APPLYING = "INSTALLING",
        RESTARTING = "RESTARTING",
        SERVICE_VERIFYING = "RESTARTING",
        PROFILE_STATE_RESET = "VERIFYING",
        PROFILE_DETECTING = "VERIFYING",
        PROFILE_RECONCILING = "VERIFYING",
        HEARTBEAT = "HEARTBEAT_WAITING",
        HEARTBEAT_WAITING = "HEARTBEAT_WAITING",
        if (grepl("restarting", pjd)) "RESTARTING" else "INSTALLING")
      # G14: repair jobs carry their reason in the stage detail — a
      # node303-class node reads "repairing: installed_package_corrupt";
      # a node298t-class node names the missing console entry point.
      if (identical(pst, "REPAIRING")) {
        rm <- cops_registry_str(pj$repair_mode %||% "repair")
        miss <- cops_registry_str(
          paste(utils::head(pj$missing_files %||% character(0), 3),
                collapse = ","))
        miss_eps <- cops_registry_str(
          paste(utils::head(pj$missing_console_scripts %||%
                            character(0), 3), collapse = ","))
        if (nzchar(miss_eps) && !identical(miss_eps, "NA")) {
          miss_eps <- sprintf(" missing console entry point: %s",
                              miss_eps)
        } else miss_eps <- ""
        pjd <- sprintf("repairing (%s)%s%s", rm,
          if (nzchar(miss) && !identical(miss, "NA"))
            sprintf(" missing=%s", miss) else "", miss_eps)
      } else if (identical(pst, "ALREADY_CURRENT")) {
        pjd <- substr(cops_registry_str(pj$detail %||%
          "installed == desired (healthy) — no package uninstall/install"),
          1, 200)
      } else if (identical(pst, "CLEAN_REMOVING")) {
        purged <- as.character(unlist(pj$clean_purged %||% character(0)))
        pjd <- substr(sprintf(
          "clean reprovision — removing installed package + runtime state%s",
          if (length(purged))
            sprintf(" (purged %s)",
                    paste(utils::head(purged, 5), collapse = ","))
          else ""), 1, 200)
      } else if (identical(pst, "PROFILE_APPLYING")) {
        pjd <- substr(sprintf("applying profile '%s' via clean reinstall",
                              cops_or_dash(pj$profile, "?")), 1, 200)
      } else if (pst %in% c("PROFILE_STATE_RESET", "PROFILE_DETECTING",
                            "PROFILE_RECONCILING")) {
        # Part J profile evidence — old/new + the schema-migration reason.
        pold <- cops_registry_str(pj$profile_previous %||%
                                  pj$profile_old %||% "")
        pnew <- cops_registry_str(pj$profile_effective %||%
                                  pj$profile_new %||% "")
        prea <- cops_registry_str(pj$profile_change_reason %||%
                                  pj$profile_reset_reason %||% "")
        bits <- tolower(gsub("_", " ", pst))
        if (nzchar(pold) && nzchar(pnew) && !identical(pold, pnew)) {
          bits <- sprintf("%s: old=%s new=%s", bits, pold, pnew)
        } else if (nzchar(pnew)) {
          bits <- sprintf("%s: %s", bits, pnew)
        }
        if (nzchar(prea)) bits <- sprintf("%s reason=%s", bits, prea)
        pjd <- substr(bits, 1, 200)
      }
      cops_agent_update_job_state(job$job_id, phase, pjd, con = con)
    } else if (st == "failed") {
      detail <- substr(as.character(
        pj$detail %||% "update failed"), 1, 500)
      # The stager's reason is the honest failure class (G2 terminals) —
      # surface it as the error code rather than a generic bucket.
      reason <- toupper(gsub("[^A-Za-z0-9]+", "_",
                             as.character(pj$reason %||% "")))
      ucode <- if (nzchar(reason)) reason else
        if (grepl("pip|download|resolve|index", tolower(detail)))
          "PIP_FAILED" else "UPDATER_JOB_FAILED"
      # Missing-file/entry-point evidence rides the detail for
      # node303/node298t-class jobs.
      miss <- cops_registry_str(
        paste(utils::head(pj$missing_files %||% character(0), 3),
              collapse = ","))
      if (nzchar(miss) && !identical(miss, "NA") &&
          !grepl("missing=", detail, fixed = TRUE))
        detail <- sprintf("%s missing=%s", detail, miss)
      miss_eps <- cops_registry_str(
        paste(utils::head(pj$missing_console_scripts %||%
                          character(0), 3), collapse = ","))
      if (nzchar(miss_eps) && !identical(miss_eps, "NA") &&
          !grepl("console entry point", detail, fixed = TRUE))
        detail <- sprintf("%s; missing console entry point: %s",
                          detail, miss_eps)
      # A restored-backup failure is ROLLED_BACK, distinct from FAILED —
      # the previous healthy install came back, not a dead node.
      mstate <- if (identical(toupper(as.character(pj$stage %||% "")),
                              "ROLLED_BACK") ||
                    isTRUE(pj$rolled_back)) "ROLLED_BACK" else "FAILED"
      cops_agent_update_job_state(job$job_id, mstate, detail,
                                  con = con, error_code = ucode)
    } else if (st == "success") {
      ver <- if (probing)
        cops_agent_get_first(asset, "/api/v1/agent/version",
                             timeout = probe_timeout) else list(ok = FALSE)
      health <- if (probing)
        cops_agent_get_first(asset, "/api/v1/agent/health",
                             timeout = probe_timeout) else list(ok = FALSE)
      contacted <- contacted || isTRUE(ver$ok) || isTRUE(health$ok)
      if (isTRUE(ver$ok) && isTRUE(health$ok)) {
        v <- as.character(ver$output$version %||%
                          ver$output$data$version %||% "")
        healthy <- identical(
          health$output$status %||% health$output$data$status %||% "", "ok")
        if (!cops_agent_version_eq(v, want)) {
          # Package reported success but the running build disagrees —
          # never mark DONE on a version mismatch.
          cops_agent_update_job_state(job$job_id, "FAILED",
            sprintf("updater reported success but agent runs version=%s (wanted %s)",
                    cops_or_dash(v, "?"), cops_or_dash(want, "?")),
            con = con, error_code = "VERSION_MISMATCH")
        } else if (healthy && beat_after_dispatch) {
          cops_agent_update_job_state(job$job_id, "COMPLETED",
            sprintf("version=%s health=ok heartbeat=fresh", v),
            con = con)
          cops_registry_upsert_asset(list(
            asset_id = asset$asset_id,
            installed_version = cops_registry_str(v)),
            con = con)
        } else if (is.finite(age) && age > 900) {
          cops_agent_update_job_state(job$job_id, "UNCONFIRMED",
            "version/health ok but no fresh heartbeat after update",
            con = con, error_code = "HEARTBEAT_TIMEOUT")
        } else {
          cops_agent_update_job_state(job$job_id, "HEARTBEAT_WAITING",
            "waiting for post-update heartbeat", con = con)
        }
      } else if (is.finite(age) && age > 600) {
        cops_agent_update_job_state(job$job_id, "UNCONFIRMED",
          "updater job succeeded but agent did not answer verify",
          con = con, error_code = "AGENT_UNAVAILABLE")
      } else {
        cops_agent_update_job_state(job$job_id, "VERIFYING", "", con = con)
      }
    }
  }
  # Interactive probe cooldown bookkeeping: one silent round marks the
  # asset so the next calls stay evidence-only until the stamp expires;
  # any contact clears it immediately.
  if (isTRUE(interactive)) {
    aid <- cops_registry_str(asset$asset_id %||% "")
    if (isTRUE(contacted)) {
      if (exists(aid, envir = .cops_agent_probe_cool))
        rm(list = aid, envir = .cops_agent_probe_cool)
    } else if (isTRUE(attempted)) {
      assign(aid, Sys.time(), envir = .cops_agent_probe_cool)
    }
  }
  invisible(TRUE)
}

# --- Fleet reconcile ----------------------------------------------------------

#' Reconcile every non-terminal update job against the nodes'
#' updater records — run once per refresh cycle so jobs cannot sit DISPATCHED
#' forever when nobody is watching the Updates tab.  Bounded work per call:
#' each asset costs at most a few short HTTP reads.
#' Reconcile every non-terminal update job against the nodes'
#' updater records — run once per refresh cycle so jobs cannot sit
#' DISPATCHED forever.  Evidence-first ordering makes heartbeat-proved
#' assets free, so the asset cap is sized for a fleet fanout: the
#' wall-clock budget remains the real guard on dead-agent stalls.
cops_agent_update_jobs_reconcile <- function(max_assets = 200L,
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
  # The fast-cycle flag mirrors open work — clear it the moment a sweep
  # drains so cops-refresh stops spawning reconcile passes.
  tryCatch(cops_update_sweep_flag_sync(con), error = function(e) NULL)
  # Stale flags: a terminal-failed last update whose target the agent
  # now verifiably runs is moot (achieved via reinstall/re-enrollment).
  # Clear the live flag — the job row stays as history.
  tryCatch({
    stale <- cops_registry_query(con, paste0(
      "SELECT a.asset_id AS aid, a.installed_version AS iv, ",
      "u.desired_version AS dv FROM assets a JOIN update_jobs u ",
      "ON u.job_id = a.last_update_job WHERE a.last_update_result ",
      "IN ('FAILED','UNCONFIRMED','ROLLED_BACK')"))
    # Older jobs recorded the literal 'latest' — resolve it to the
    # newest published wheel before comparing, or the flag never clears.
    pub <- cops_agent_latest_published_version()
    if (is.data.frame(stale)) for (i in seq_len(nrow(stale))) {
      dv <- stale$dv[i]
      if (!nzchar(cops_registry_str(dv)) ||
          identical(cops_registry_str(dv), "latest")) dv <- pub
      if (cops_agent_version_eq(stale$iv[i], dv)) {
        cops_registry_upsert_asset(list(
          asset_id = stale$aid[i], last_update_job = "",
          last_update_result = ""), con)
      }
    }
  }, error = function(e) NULL)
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

#' Newest cops-agent version published to the package repo — the source
#' of truth for "latest" on dev builds (the releases table only tracks
#' registered production releases).  "" when unreadable.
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
    # The 2.5s UI poll drives this — bounded probes keep a dark,
    # mid-reinstall agent from stacking connect timeouts on the event
    # loop during a fleet fanout.
    tryCatch(cops_agent_update_jobs_refresh(asset, con = con,
                                            interactive = TRUE),
             error = function(e) NULL)
    df <- cops_registry_query(con,
      "SELECT * FROM update_jobs WHERE job_id = ?", list(job_id))
  }
  list(ok = TRUE, data = as.list(df[1L, , drop = FALSE]))
}

#' Release registration (release hook) — records the release, then returns
#' the rollout plan.  It NEVER runs pip itself.
cops_svc_release_register <- function(version, channel = "production",
                                      notes = "", actor = "",
                                      state = "AVAILABLE") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  # One channel — every registered release is production, whatever the
  # caller passed.
  cops_agent_release_register(version, "production", notes, actor, state)
  list(ok = TRUE, data = list(version = version, channel = "production",
                              plan = cops_agent_rollout_plan(version)))
}

#' Release plan: which assets a release would update — the flat eligible
#' set of cops_update_fleet_plan() in stable hostname order.  Read-only:
#' nothing dispatches from here.
cops_agent_rollout_plan <- function(version, channel = "production") {
  plan <- cops_update_fleet_plan(version, release_channel = channel,
                                 mode = "rollout")
  el <- plan$eligible
  if (!nrow(el)) return(character(0))
  as.character(el$asset_id[order(el$hostname, el$asset_id)])
}

# --- Rollout pause gate -------------------------------------------------------

#' Durable operator pause for the agent-update rollout.  A one-line flag
#' file beside the agent registry (`agent-rollout-paused`, contents
#' "<iso-timestamp>\t<actor>") survives restarts, is a metadata read on
#' every dispatch, and needs no schema or migration.  Pause halts
#' FUTURE dispatch only — update_jobs already in flight keep running
#' and reconciling; the flag never recalls or cancels them.
cops_agent_rollout_pause_path <- function() {
  dir <- tryCatch(dirname(cops_registry_path()), error = function(e) "")
  if (!nzchar(dir)) return("")
  file.path(dir, "agent-rollout-paused")
}

#' Cheap paused-state read — file existence plus the recorded actor /
#' timestamp line, never a DB hit.  Safe on every dispatch and render.
cops_agent_rollout_paused <- function() {
  p <- cops_agent_rollout_pause_path()
  if (!nzchar(p) || !file.exists(p)) {
    return(list(paused = FALSE, paused_by = "", paused_at = ""))
  }
  ln <- tryCatch(readLines(p, warn = FALSE, n = 1L)[1L],
                 error = function(e) "")
  parts <- strsplit(cops_or_dash(ln, ""), "\t", fixed = TRUE)[[1L]]
  list(paused = TRUE,
       paused_at = cops_or_dash(parts[1L], ""),
       paused_by = cops_or_dash(parts[2L], ""))
}

#' Set/clear the rollout pause (operator surface — UI + API route).
#' Writes or removes the flag file and audits the transition.
cops_svc_agent_rollout_pause <- function(paused = TRUE, actor = "",
                                         reason = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  paused <- isTRUE(paused)
  p <- cops_agent_rollout_pause_path()
  if (!nzchar(p)) {
    return(cops_error("backend_failure", "no registry path for pause flag"))
  }
  ok <- tryCatch({
    if (paused) {
      writeLines(sprintf("%s\t%s",
        format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
        cops_or_dash(actor, "unknown")), p)
    } else if (file.exists(p)) {
      unlink(p)
    }
    TRUE
  }, error = function(e) FALSE)
  cops_audit_log(if (paused) "agent_rollout_pause" else "agent_rollout_resume",
                 target = "fleet", reason = cops_or_dash(reason, ""),
                 result = if (ok) "ok" else "failed", actor = actor)
  if (!ok) {
    return(cops_error("backend_failure",
                      "could not write the rollout pause flag"))
  }
  list(ok = TRUE, data = c(cops_agent_rollout_paused(),
                           list(action = if (paused) "paused" else "resumed")))
}

# --- Automatic rollout advance ------------------------------------------------

AGENT_UPDATE_TERMINAL <- c("COMPLETED", "SUCCESS", "FAILED", "UNCONFIRMED",
                           "ROLLED_BACK")

#' Fast-cycle sweep flag.  cops-refresh checks this file every loop
#' (~2 min) and runs `cops-collect reconcile-tick` only while it exists —
#' open update children then seal minutes after the post-restart
#' heartbeat instead of waiting out the 30-minute node cycle.  Armed by
#' job creation, cleared by reconcile when nothing open remains.  A flag
#' missing while work is open self-heals: the next job create arms it,
#' and the node-cycle `rollout-tick` still reconciles as the fallback.
cops_update_sweep_flag_path <- function() {
  dir <- cops_or_dash(cops_site()$cache_dir, "")
  if (!nzchar(dir)) return("")
  file.path(dir, "update-sweep-active")
}

cops_update_sweep_flag_arm <- function() {
  p <- cops_update_sweep_flag_path()
  if (!nzchar(p)) return(invisible(FALSE))
  invisible(isTRUE(tryCatch({
    writeLines(format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"), p)
    TRUE
  }, error = function(e) FALSE)))
}

#' Re-derive the flag from the authoritative ledgers — open update_jobs
#' or active profile_jobs arm it, anything else clears it.  Called at the
#' end of every reconcile pass so a finished sweep stops the fast cycle.
cops_update_sweep_flag_sync <- function(con = NULL) {
  p <- cops_update_sweep_flag_path()
  if (!nzchar(p)) return(invisible(FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  open_u <- tryCatch(cops_registry_query(con, sprintf(
    "SELECT COUNT(*) AS n FROM update_jobs WHERE state NOT IN (%s)",
    paste(sprintf("'%s'", AGENT_UPDATE_TERMINAL), collapse = ","))),
    error = function(e) NULL)
  open_p <- tryCatch(cops_registry_query(con, sprintf(
    "SELECT COUNT(*) AS n FROM profile_jobs WHERE state IN (%s)",
    paste(sprintf("'%s'", COPS_PROFILE_JOB_ACTIVE), collapse = ","))),
    error = function(e) NULL)
  open <- suppressWarnings(as.integer(open_u$n %||% 0L)) +
        suppressWarnings(as.integer(open_p$n %||% 0L))
  if (isTRUE(open > 0L)) return(cops_update_sweep_flag_arm())
  invisible(tryCatch({
    if (file.exists(p)) unlink(p)
    FALSE
  }, error = function(e) FALSE))
}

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

#' Release target for the adoption view: the newest AVAILABLE registered
#' release — one channel (production), so at most one row, possibly none.
cops_agent_rollout_targets <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  rel <- cops_registry_query(con,
    "SELECT version FROM releases WHERE state = 'AVAILABLE'")
  if (!nrow(rel)) return(data.frame(version = character(0),
                                    channel = character(0),
                                    stringsAsFactors = FALSE))
  vers <- as.character(rel$version)
  top <- vers[order(numeric_version(
    sub("\\.dev(\\d+)$", ".0.\\1", vers)), decreasing = TRUE)][1]
  data.frame(version = top, channel = "production",
             stringsAsFactors = FALSE)
}

#' Release-adoption snapshot for the UI: flat totals for a version.
cops_agent_rollout_status <- function(version, channel = "production") {
  aids <- cops_agent_rollout_plan(version, channel)
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  fleet <- cops_agent_fleet()
  cur <- if (is.data.frame(fleet) && nrow(fleet)) {
    stats::setNames(as.character(fleet$installed_version %||% ""),
                    as.character(fleet$asset_id))
  } else character(0)
  jobs <- lapply(aids, function(aid)
    cops_agent_update_job_for(aid, version, con))
  states <- vapply(jobs, function(j) if (is.null(j)) "" else
    as.character(j$state %||% ""), character(1))
  list(
    total = length(aids),
    done = sum(vapply(aids, function(aid)
      identical(cur[[aid]], version), logical(1))),
    in_flight = sum(!states %in% c("", AGENT_UPDATE_TERMINAL)),
    failed = sum(states %in% c("FAILED", "UNCONFIRMED", "ROLLED_BACK")))
}
