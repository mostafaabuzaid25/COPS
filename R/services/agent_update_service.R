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
#' published wheel — never dispatched literally.  Returns
#' list(ok, version, error_code, reason).
cops_agent_update_resolve_version <- function(desired_version,
                                              channel = NULL) {
  want <- cops_registry_str(desired_version %||% "")
  if (is.na(want) || !nzchar(want) || identical(want, "latest")) {
    want <- if (is.null(channel)) cops_agent_latest_published_version()
      else cops_agent_update_latest_for_channel(channel)
    if (!nzchar(cops_or_dash(want, ""))) {
      # Diagnostic: registered-but-unbuilt releases are the common cause —
      # name them so the operator sees the publish step, not a mystery.
      pending <- tryCatch({
        con <- cops_registry_db(); cops_registry_init(con)
        on.exit(cops_registry_close(con))
        cops_registry_query(con, paste0(
          "SELECT version FROM releases WHERE state = 'AVAILABLE'",
          if (!is.null(channel))
            sprintf(" AND channel = '%s'",
                    gsub("'", "", cops_update_channel_normalize(channel)))
          else ""))$version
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

#' Newest deployable version for a channel: a registered AVAILABLE release
#' whose wheel exists in the package index.  Development wheels are never
#' registered, so the development channel resolves to the newest published
#' wheel overall.  "" when nothing qualifies.
cops_agent_update_latest_for_channel <- function(channel) {
  ch <- cops_update_channel_normalize(channel)
  if (identical(ch, "development"))
    return(cops_agent_latest_published_version())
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
             "WHERE channel = ? AND state = 'AVAILABLE'"), list(ch))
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
#' order.  Returns list(ok, output, endpoint, error_code).
cops_agent_fetch_first <- function(asset, path, timeout = 8L, query = "",
                                   port = NULL) {
  tls <- cops_agent_tls(asset)
  eps <- cops_agent_endpoint_candidates(asset, path, port = port)
  if (!length(eps)) {
    return(list(ok = FALSE, output = "no agent route",
                error_code = "AGENT_UNAVAILABLE", endpoint = NULL))
  }
  last <- list(ok = FALSE, output = "no agent route",
               error_code = "UPDATER_UNREACHABLE", endpoint = NULL)
  for (ep in eps) {
    u <- if (nzchar(query)) sprintf("%s?%s", ep$url, query) else ep$url
    res <- cops_curl_get_json(u, token = cops_exporter_token(),
                              timeout = timeout, ca = tls$ca,
                              cert = tls$cert, key = tls$key,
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
                                 port = NULL) {
  cops_agent_fetch_first(asset, path, timeout = timeout, query = query,
                         port = port)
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
                                  group_id = NULL, override_channel = FALSE,
                                  clean = FALSE) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) return(cops_error("not_found", "unknown asset"))
  # Exact version is mandatory — resolve "latest" against the asset's own
  # channel and verify the release gate before any job exists.  The job's
  # recorded channel is always the release's registered channel — the
  # `channel` argument is API surface only and decides nothing.
  dv <- cops_registry_str(desired_version %||% "")
  resolve_ch <- if (is.na(dv) || !nzchar(dv) || identical(dv, "latest"))
    cops_update_channel_normalize(asset$update_channel) else NULL
  gate <- cops_agent_update_resolve_version(desired_version, resolve_ch)
  if (!isTRUE(gate$ok)) {
    return(cops_error("invalid_request",
                      sprintf("%s: %s", gate$error_code, gate$reason),
                      data = list(error_code = gate$error_code)))
  }
  version <- gate$version
  rc <- cops_or_dash(gate$channel, cops_update_release_channel(version))
  override_used <- isTRUE(override_channel) &&
    !cops_update_channel_allows(rc, asset$update_channel)
  el <- cops_update_eligibility(asset, version, rc, mode = "manual",
                                override_channel = override_channel)
  if (!isTRUE(el$eligible)) {
    if (identical(el$reason, "channel_mismatch"))
      return(cops_error(
        "channel_mismatch",
        sprintf("release %s is on the %s channel; asset %s is on %s",
                version, rc,
                cops_or_dash(asset$asset_id, asset_id),
                cops_update_channel_normalize(asset$update_channel)),
        data = list(error_code = "CHANNEL_MISMATCH",
                    release_channel = rc,
                    asset_channel = cops_update_channel_normalize(
                      asset$update_channel))))
    if (identical(el$reason, "policy_pinned"))
      return(cops_error(
        "policy_pinned",
        sprintf("asset %s update policy is pinned",
                cops_or_dash(asset$asset_id, asset_id)),
        data = list(error_code = "POLICY_PINNED")))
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
  if (isTRUE(override_used)) {
    tryCatch(cops_audit_log(
      "agent.update.channel_override",
      target = cops_or_dash(asset$asset_id, asset_id),
      reason = sprintf("version=%s release_channel=%s asset_channel=%s",
                       version, rc,
                       cops_update_channel_normalize(asset$update_channel)),
      result = "dispatched", actor = actor, email = FALSE),
      error = function(e) NULL)
  }
  job_id <- cops_agent_update_job_create(asset_id, actor, version, rc,
                                         parent_id = parent_id,
                                         attempt = attempt,
                                         group_id = group_id,
                                         channel_override = override_used)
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

#' TRUE when fleet Update-All is explicitly enabled — gated off by
#' default until single-node update is proven reproducible
#' (COPS_AGENT_UPDATE_ALL=1 re-enables).
cops_agent_update_all_enabled <- function() {
  identical(as.character(
    tryCatch(cops_site()$agent_update_all,
             error = function(e) "") %||% ""), "1") ||
    identical(Sys.getenv("COPS_AGENT_UPDATE_ALL", ""), "1")
}

#' Work-file paths for one fleet Update-All dispatch.  The pidfile is the
#' liveness signal: a later click (or a status poll) can tell a live worker
#' from a journal row orphaned by a crashed/killed process.
cops_agent_update_all_paths <- function(group_id) {
  dir <- cops_or_dash(tryCatch(cops_site()$cache_dir, error = function(e) ""),
                    "")
  if (!nzchar(dir)) dir <- tempdir()
  dir <- file.path(dir, "agent-updates")
  list(dir = dir,
       pid = file.path(dir, sprintf("%s.pid", group_id)),
       out = file.path(dir, sprintf("%s.out", group_id)),
       err = file.path(dir, sprintf("%s.err", group_id)),
       payload = file.path(dir, sprintf("%s.json", group_id)))
}

#' TRUE while the recorded worker PID is a live `agent-update-all-run`
#' cops-collect process.  /proc cmdline match guards against PID reuse —
#' a recycled PID from an unrelated process does not count as alive.
#' (cmdline is NUL-separated and rawToChar throws on embedded NULs, so
#' the zero bytes are dropped before decoding.)
cops_agent_update_all_alive <- function(group_id) {
  p <- cops_agent_update_all_paths(group_id)
  if (!file.exists(p$pid)) return(FALSE)
  pid <- trimws(tryCatch(readLines(p$pid, warn = FALSE, n = 1L),
                         error = function(e) ""))
  if (!grepl("^[0-9]+$", pid)) return(FALSE)
  cmd_file <- file.path("/proc", pid, "cmdline")
  if (!file.exists(cmd_file)) return(FALSE)
  cmdline <- tryCatch({
    bytes <- readBin(cmd_file, "raw", 4096)
    rawToChar(bytes[bytes != as.raw(0L)])
  }, error = function(e) "")
  grepl("agent-update-all-run", cmdline, fixed = TRUE)
}

#' Most recent fleet Update-All parent row from the jobs journal, or NULL.
cops_agent_update_all_last <- function(con) {
  df <- tryCatch(DBI::dbGetQuery(con, paste0(
    "SELECT * FROM jobs WHERE id LIKE 'upd-all-%' ",
    "ORDER BY created_at DESC LIMIT 1")), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(NULL)
  as.list(df[1L, , drop = FALSE])
}

#' Write one fleet Update-All parent row to the jobs journal.
cops_agent_update_all_journal <- function(group_id, version, actor, status,
                                        progress, message) {
  if (!exists("cops_job_journal_write", mode = "function")) {
    return(invisible(FALSE))
  }
  tryCatch(cops_job_journal_write(list(
    id = group_id, job_id = group_id, type = "agent",
    target = "fleet",
    command = sprintf("AGENT UPDATE ALL -> %s", version),
    actor = actor, requested_by = actor, status = status,
    progress = progress, message = message)),
    error = function(e) NULL)
  invisible(TRUE)
}

#' Start a fleet-wide "Update All" dispatch and return immediately.
#'
#' The per-asset loop runs in a DETACHED cops-collect worker
#' (`agent-update-all-run`): hundreds of serial per-node updater
#' preflights must never block the Shiny event loop or the API dispatch
#' thread.  This function does only registry/journal work — permission,
#' feature gate, version resolution, in-flight dedup, parent-row
#' journaling — then spawns the worker and returns the group handle.
#' Disabled by default — single-node update must prove reproducible first.
cops_svc_agent_update_all <- function(desired_version = "latest",
                                      channel = "production", actor = "",
                                      override_channel = FALSE) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  if (!cops_agent_update_all_enabled()) {
    return(cops_error("disabled", paste0(
      "fleet Update-All is gated off until single-node update is proven ",
      "reproducible (set COPS_AGENT_UPDATE_ALL=1 to enable)")))
  }
  gate <- cops_agent_update_resolve_version(
    desired_version, cops_update_channel_normalize(channel))
  if (!isTRUE(gate$ok)) {
    return(cops_error("invalid_request",
                      sprintf("%s: %s", gate$error_code, gate$reason),
                      data = list(error_code = gate$error_code)))
  }
  fleet <- cops_agent_fleet()
  if (!is.data.frame(fleet) || !nrow(fleet)) {
    return(cops_error("not_found", "no enrolled agents"))
  }
  # In-flight dedup: while a live worker owns the dispatch, a repeated
  # Update-All returns the running group rather than forking a second
  # sweep.  A stale "running" row with a dead worker is sealed as failed
  # so history never claims a dispatch that silently died.
  jcon <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (!is.null(jcon)) {
    on.exit(tryCatch(DBI::dbDisconnect(jcon), error = function(e) NULL),
            add = TRUE)
    last <- cops_agent_update_all_last(jcon)
    if (!is.null(last) &&
        identical(as.character(last$status), "running")) {
      gid <- as.character(last$id)
      if (cops_agent_update_all_alive(gid)) {
        # Report the live run's actual target, not the requested one —
        # a different-version click attaches to the in-flight sweep.
        running_ver <- sub(".*->\\s*", "",
                           as.character(last$command %||% ""))
        if (!nzchar(running_ver)) running_ver <- gate$version
        msg <- if (identical(running_ver, gate$version))
                 "fleet update already dispatching"
               else sprintf(
                 "fleet update already dispatching (target %s)",
                 running_ver)
        return(list(ok = TRUE, duplicate = TRUE, data = list(
          group_id = gid, desired_version = running_ver,
          channel = channel, state = "DISPATCHING",
          message = msg)))
      }
      cops_agent_update_all_journal(
        gid, gate$version, actor, "failed",
        progress = as.numeric(last$progress %||% 0),
        message = "dispatch worker exited before completing")
    }
  }
  # Jobs-tab parent row: every per-asset update job carries this id in
  # group_id so the fleet dispatch renders as one expandable group.
  group_id <- sprintf("upd-all-%s", format(Sys.time(), "%Y%m%d-%H%M%S"))
  if (!is.null(jcon)) {
    for (n in 2:99) {
      clash <- tryCatch(DBI::dbGetQuery(jcon,
        "SELECT 1 AS x FROM jobs WHERE id = ?", list(group_id)),
        error = function(e) NULL)
      if (is.null(clash) || !nrow(clash)) break
      group_id <- sprintf("upd-all-%s-%d",
                          format(Sys.time(), "%Y%m%d-%H%M%S"), n)
    }
  }
  cops_agent_update_all_journal(
    group_id, gate$version, actor, "running", 0,
    "dispatching per-asset update jobs")
  paths <- cops_agent_update_all_paths(group_id)
  spawned <- tryCatch({
    dir.create(paths$dir, recursive = TRUE, showWarnings = FALSE)
    payload <- jsonlite::toJSON(list(
      group_id = group_id, version = gate$version,
      channel = cops_or_dash(gate$channel, channel), actor = actor,
      override_channel = isTRUE(override_channel)), auto_unbox = TRUE)
    writeLines(as.character(payload), paths$payload)
    cmd <- sprintf("COPS_ACTOR=%s %s agent-update-all-run %s",
                   shQuote(cops_or_dash(actor, "")),
                   shQuote(COPS_CONFIG$collector),
                   shQuote(paths$payload))
    cops_start_background(cmd, paths$out, paths$err, paths$pid)
  }, error = function(e) e)
  if (!isTRUE(spawned)) {
    cops_agent_update_all_journal(
      group_id, gate$version, actor, "failed", 1,
      sprintf("could not spawn the fleet dispatch worker: %s",
              cops_or_dash(if (inherits(spawned, "error"))
                conditionMessage(spawned) else "", "spawn refused")))
    return(cops_error("backend_unreachable",
                      "could not spawn the fleet dispatch worker",
                      data = list(group_id = group_id)))
  }
  list(ok = TRUE, data = list(
    desired_version = gate$version, channel = channel,
    group_id = group_id, state = "DISPATCHING",
    dispatched = 0L, job_ids = character(0),
    already_current = 0L, in_flight = 0L, skipped = 0L,
    failed = list(),
    message = "fleet update dispatch started"))
}

#' Fleet Update-All worker — runs inside the detached cops-collect
#' `agent-update-all-run` process spawned by cops_svc_agent_update_all().
#' Iterates the fleet serially (per-asset dispatch = create job row +
#' preflight + POST to the node updater), journaling parent-row progress
#' periodically so the UI sees live counts.  Node-side updater concurrency
#' does the parallelism — the edge only ever dispatches.
cops_agent_update_all_run <- function(group_id, version, channel, actor,
                                      override_channel = FALSE) {
  group_id <- cops_or_dash(group_id, "")
  version <- cops_or_dash(version, "")
  if (!nzchar(group_id) || !nzchar(version)) {
    return(cops_error("invalid_request", "group_id and version required"))
  }
  plan <- cops_update_fleet_plan(version, release_channel = channel,
                                 mode = "fleet",
                                 override_channel = override_channel)
  if (isTRUE(override_channel)) {
    tryCatch(cops_audit_log(
      "agent.update_all.channel_override", target = group_id,
      reason = sprintf("version=%s release_channel=%s",
                       version, plan$channel),
      result = "sweep", actor = actor, email = FALSE),
      error = function(e) NULL)
  }
  if (!nrow(plan$eligible) && plan$counts$total == 0L) {
    cops_agent_update_all_journal(group_id, version, actor, "failed", 1,
                                  "no enrolled agents")
    return(cops_error("not_found", "no enrolled agents"))
  }
  channel <- plan$channel
  eligible <- as.character(plan$eligible$asset_id)
  total <- plan$counts$total
  dispatched <- character(0)
  failed <- list()
  skipped <- plan$counts$excluded
  already <- 0L
  inflight <- 0L
  for (i in seq_along(eligible)) {
    aid <- eligible[[i]]
    # Update All is a fleet reprovision — every node removes the
    # installed package, purges runtime state, and reinstalls the
    # desired version clean (pending desired_profile rides the dispatch
    # so a profile change lands during the reinstall).
    res <- cops_svc_agent_update(aid, version, channel, actor = actor,
                                 group_id = group_id,
                                 override_channel = override_channel,
                                 clean = TRUE)
    if (isTRUE(res$ok)) {
      if (isTRUE(res$already_current)) already <- already + 1L
      else if (isTRUE(res$duplicate)) inflight <- inflight + 1L
      else if (nzchar(cops_or_dash(res$data$job_id, ""))) {
        dispatched <- c(dispatched, res$data$job_id)
      }
    } else {
      failed[[aid]] <- sprintf("%s: %s",
        cops_or_dash(res$data$error_code %||% res$error$code, "FAILED"),
        cops_or_dash(res$error$message %||% res$data$message, "failed"))
    }
    # Parent-row heartbeat: refresh progress (and updated_at liveness)
    # every 10 assets and on the final iteration.
    if (i %% 10L == 0L || i == length(eligible)) {
      cops_agent_update_all_journal(
        group_id, version, actor, "running", i / max(total, 1L),
        sprintf(paste0("dispatching per-asset update jobs ",
                       "(%d/%d — %d dispatched, %d current, %d in flight, ",
                       "%d skipped, %d failed)"),
                i, total, length(dispatched), already, inflight,
                skipped, length(failed)))
    }
  }
  nfail <- length(failed)
  # Nothing dispatched and nothing already converging = genuine failure;
  # a sweep whose assets were all already current or in flight achieved
  # the desired state (dedup against a sibling run is success, not error).
  done_status <- if (nfail && !length(dispatched) && !already && !inflight)
                   "failed" else "done"
  by_reason <- paste(vapply(names(plan$counts$by_reason), function(r)
    sprintf("%s:%d", r, plan$counts$by_reason[[r]]), character(1)),
    collapse = ",")
  cops_agent_update_all_journal(
    group_id, version, actor, done_status, 1,
    sprintf(paste0("dispatched %d update job%s%s%s%s%s"),
      length(dispatched), if (length(dispatched) == 1) "" else "s",
      if (already) sprintf(", %d already current", already) else "",
      if (inflight) sprintf(", %d already in flight", inflight) else "",
      if (skipped) sprintf(", %d skipped (%s)", skipped, by_reason) else "",
      if (nfail) sprintf(", %d failed to dispatch", nfail) else ""))
  list(ok = TRUE, data = list(
    desired_version = version, channel = channel,
    group_id = group_id, state = "DONE",
    dispatched = length(dispatched), job_ids = dispatched,
    already_current = already, in_flight = inflight,
    skipped = skipped, by_reason = plan$counts$by_reason,
    failed = failed))
}

#' Fleet Update-All status for UI/API polling — journal parent row plus
#' per-asset job counts, reads only.  A "running" parent whose worker PID
#' is gone reports INTERRUPTED: the row can never seal itself, so the
#' status read is the only honest signal left.
cops_svc_agent_update_all_status <- function(group_id, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.read)) {
    return(cops_error("forbidden", "Permission denied: agent.read"))
  }
  group_id <- cops_or_dash(group_id, "")
  if (!nzchar(group_id)) {
    return(cops_error("invalid_request", "group_id required"))
  }
  jcon <- tryCatch(cops_job_db(), error = function(e) NULL)
  if (is.null(jcon)) {
    return(cops_error("backend_unreachable", "jobs database unavailable"))
  }
  on.exit(tryCatch(DBI::dbDisconnect(jcon), error = function(e) NULL),
          add = TRUE)
  jdf <- tryCatch(DBI::dbGetQuery(jcon,
    "SELECT * FROM jobs WHERE id = ?", list(group_id)),
    error = function(e) NULL)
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
  # Engine parent rows (job_type = agent.update_all) have no dispatch
  # pid file — liveness is the engine state itself: non-terminal rows
  # are live (a stale running lease is reaped to interrupted by the
  # worker engine, never reclassified here).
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
  alive <- cops_agent_update_all_alive(group_id)
  status <- cops_or_dash(jrow$status, "")
  interrupted <- identical(status, "running") && !alive
  if (interrupted) {
    # Seal the stale running row so the Jobs tab stops claiming a dead
    # dispatch is live.  Idempotent: a racing heartbeat would simply
    # rewrite the row; alive() is /proc-verified so this only fires on
    # a genuinely dead worker (e.g. service restart killed the cgroup).
    cops_agent_update_all_journal(
      group_id, sub(".*->\\s*", "", as.character(jrow$command %||% "")),
      actor, "failed", as.numeric(jrow$progress %||% 0),
      "dispatch worker exited before completing")
    status <- "failed"
    jrow$message <- "dispatch worker exited before completing"
  }
  state <- if (interrupted) "INTERRUPTED"
           else if (identical(status, "running")) "DISPATCHING"
           else if (identical(status, "done")) "DONE" else "FAILED"
  list(ok = TRUE, data = list(
    group_id = group_id, state = state, status = status,
    progress = as.numeric(jrow$progress %||% 0),
    message = cops_or_dash(jrow$message, ""),
    worker_alive = alive,
    jobs_total = jobs_total, jobs_done = jobs_done,
    jobs_failed = jobs_failed))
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

#' POST the update action to the cops-updater API (:3837).  Dispatch uses
#' ONE preflight-verified endpoint (tls_server_name + connect_address via
#' --resolve) — no blind fan-out over names the cert may not cover.  The
#' body carries everything the staged pip install needs — a short-TTL
#' repo key and the canonical edge URL — so the update is reproducible
#' even on nodes whose pip-repo.conf/repo.key are missing or whose
#' agent.yml still holds a stale server.  request_id is always the fresh
#' per-attempt job_id — replay protection on the node consumes it once.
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
    repo_key = repo_key),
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
    repo_key = repo_key), auto_unbox = TRUE)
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
    repo_key = repo_key), auto_unbox = TRUE)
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
  }, error = function(e) NULL)
  invisible(TRUE)
}

#' Reconcile open PROFILE_* jobs against heartbeat-reported effective
#' state — runs on the rollout tick so a batch cannot sit APPLYING forever.
#' Completion is the agent's reported effective profile matching desired
#' (auto completes when the agent reports profile_mode=auto).
cops_agent_profile_jobs_reconcile <- function(max_assets = 32L,
                                              budget_s = 60L) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  open <- tryCatch(cops_registry_query(con, sprintf(
    paste0("SELECT * FROM profile_jobs WHERE state IN (%s) ",
           "ORDER BY created_at"),
    paste(sprintf("'%s'", COPS_PROFILE_JOB_ACTIVE), collapse = ","))),
    error = function(e) NULL)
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
    applied_at <- suppressWarnings(as.POSIXct(
      cops_registry_str(j$dispatched_at %||% j$created_at),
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
    # Registry timestamps are ISO ("YYYY-MM-DDTHH:MM:SS[.fff]Z" — the
    # job-state writer stamps %OS3); rows touched by raw SQL may carry
    # sqlite's "YYYY-MM-DD HH:MM:SS" — %OS accepts the optional fraction.
    parse_ts <- function(x) {
      t <- suppressWarnings(as.POSIXct(x, format = "%Y-%m-%dT%H:%M:%OSZ",
                                     tz = "UTC"))
      if (is.na(t)) t <- suppressWarnings(as.POSIXct(
        x, format = "%Y-%m-%d %H:%M:%OS", tz = "UTC"))
      t
    }
    dispatched_at <- parse_ts(job$dispatched_at %||% job$created_at %||% NA)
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
      # comp303-class node reads "repairing: installed_package_corrupt";
      # a compt298-class node names the missing console entry point.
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
      # comp303/compt298-class jobs.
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
      ver <- cops_agent_get_first(asset, "/api/v1/agent/version",
                                  timeout = 8L)
      health <- cops_agent_get_first(asset, "/api/v1/agent/health",
                                     timeout = 8L)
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
  invisible(TRUE)
}

# --- Fleet reconcile ----------------------------------------------------------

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
                                      notes = "", actor = "",
                                      state = "AVAILABLE") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.update)) {
    return(cops_error("forbidden", "Permission denied: agent.update"))
  }
  cops_agent_release_register(version, channel, notes, actor, state)
  list(ok = TRUE, data = list(version = version, channel = channel,
                              rollout = cops_agent_rollout_plan(version,
                                                                channel)))
}

#' Rollout plan: which rings/assets a release should update — the rollout
#' mode of cops_update_fleet_plan() grouped by canonical ring.
cops_agent_rollout_plan <- function(version, channel = "production") {
  plan <- cops_update_fleet_plan(version, release_channel = channel,
                                 mode = "rollout")
  rings <- stats::setNames(rep(list(character(0)),
                               length(COPS_UPDATE_RINGS)),
                           COPS_UPDATE_RINGS)
  el <- plan$eligible
  if (nrow(el)) {
    for (r in intersect(COPS_UPDATE_RINGS, unique(el$ring))) {
      rings[[r]] <- as.character(el$asset_id[el$ring == r])
    }
  }
  rings
}

# --- Automatic rollout advance ------------------------------------------------

AGENT_UPDATE_TERMINAL <- c("COMPLETED", "SUCCESS", "FAILED", "UNCONFIRMED",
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
  gate <- cops_agent_release_available(version)
  if (!isTRUE(gate$ok)) return(invisible(NULL))
  channel <- cops_update_release_channel(version)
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

#' Rollout targets for the collector tick: the newest AVAILABLE registered
#' release per channel — one row per channel, possibly empty.
cops_agent_rollout_targets <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  rel <- cops_registry_query(con,
    "SELECT version, channel FROM releases WHERE state = 'AVAILABLE'")
  empty <- data.frame(version = character(0), channel = character(0),
                      stringsAsFactors = FALSE)
  if (!nrow(rel)) return(empty)
  rel$channel <- vapply(rel$channel, cops_update_channel_normalize,
                        character(1))
  do.call(rbind, lapply(split(rel, rel$channel), function(d) {
    vers <- as.character(d$version)
    top <- vers[order(numeric_version(
      sub("\\.dev(\\d+)$", ".0.\\1", vers)), decreasing = TRUE)][1]
    data.frame(version = top, channel = d$channel[1L],
               stringsAsFactors = FALSE)
  }))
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
