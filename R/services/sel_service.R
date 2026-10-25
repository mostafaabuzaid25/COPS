# =============================================================================
# sel_service.R — CopsSelService: the single source-agnostic SEL boundary
# =============================================================================
#
# One service decides WHERE a node's SEL comes from — the UI never picks a
# transport:
#
#   read(node):    Transport order is site$sel_source / COPS_SEL_SOURCE:
#                  "oob_first" (default) runs the FreeIPMI `ipmi-sel`
#                  OOB read first — an explicit control-plane use
#                  requiring the verified BMC endpoint, a bound
#                  credential, and the oob.sel.read permission — and
#                  falls back to the legacy agent lane when the OOB
#                  read fails or is unavailable.  "agent_first" is the
#                  legacy order; "oob_only"/"agent_only" pin a single
#                  transport.  A successful read with ZERO events is a
#                  valid result ("SEL EMPTY") and never triggers the
#                  secondary transport.
#
#   clear(node):   The legacy agent lane is attempted first; the OOB
#                  `ipmi-sel --clear` control op runs ONLY when the agent
#                  definitively could not execute (agent_offline /
#                  unreachable / unsupported — retired agents always
#                  report unsupported, so OOB is the effective clear
#                  path).  An explicit authorization denial, archive
#                  failure, command failure, or verification failure
#                  means the agent was reached — no second destructive
#                  clear is ever dispatched.  Exactly one provider
#                  executes per request; a single refresh read follows
#                  a successful fallback clear.
#
#   source_status(node): which source currently serves the node.
#
# Successful reads publish the normalized SEL record into the collection
# store (collection/ipmi/<node>.json + merged/all.json) with source/transport
# provenance — the same patch discipline cops-sel-live uses — so the Node
# SEL tab and the Hardware Issues workspace consume identical data without
# knowing which transport carried it.  Provenance (source_type, transport,
# source_label) is metadata; physical event identity for dedup stays on the
# event fields (record id/timestamp/sensor/description).
#
# The OOB lane remains a control plane: every SEL read is
# operator-triggered (UI refresh, API call, explicit cops-sel-live
# fan-out) — there is no scheduled SEL sweep — so an oob_first order
# never becomes BMC polling or telemetry.
# =============================================================================

#' Stamp a read result with normalized source provenance.
cops_sel_stamp_source <- function(res, source_type, transport, label) {
  if (is.null(res) || !isTRUE(res$ok) || is.null(res$data)) return(res)
  res$data$source_type <- source_type
  res$data$transport <- transport
  res$data$source_label <- label
  res
}

#' Agent-source error statuses where the clear provably did NOT execute —
#' the only states allowed to fall back to the OOB provider.  "timeout" is
#' deliberately absent: a timed-out POST may have been delivered, and the
#' rule is never clear twice.
COPS_SEL_CLEAR_FALLBACK_OK <- c("agent_offline", "unreachable",
                                "unsupported", "not_supported")

#' Whether an OOB SEL operation can even be attempted for this node/actor —
#' provider enabled + verified endpoint + bound credential + permission.
#' Metadata checks only; no BMC contact.
cops_sel_oob_available <- function(node, actor, permission = "oob.sel.read") {
  if (!isTRUE(tryCatch(cops_oob_enabled(), error = function(e) FALSE))) {
    return(list(ok = FALSE, error_code = "oob_disabled",
                message = "OOB provider is disabled on this deployment"))
  }
  perm <- COPS_PERMISSIONS[[permission]]
  if (is.null(perm) ||
      !isTRUE(tryCatch(cops_is_permitted(actor, perm),
                     error = function(e) FALSE))) {
    return(list(ok = FALSE, error_code = "permission_denied",
                message = sprintf("Permission denied: %s", permission)))
  }
  ep <- tryCatch(cops_oob_endpoint(node), error = function(e) NULL)
  if (is.null(ep) || !isTRUE(ep$ok)) {
    return(list(ok = FALSE, error_code = cops_or_dash(ep$error_code, "endpoint_missing"),
                message = cops_or_dash(ep$message, "no verified BMC endpoint")))
  }
  if (!isTRUE(ep$cred$ok)) {
    return(list(ok = FALSE, error_code = cops_or_dash(ep$cred$error_code, "credential_missing"),
                message = cops_or_dash(ep$cred$message, "no bound OOB credential")))
  }
  list(ok = TRUE)
}

#' Update one node's stored SEL record under the shared collection lock.
#'
#' `update_fn(old_sel)` receives the node's previous stored SEL record (or
#' an empty list) and returns the replacement.  The per-domain ipmi record
#' and the merged snapshot node are written atomically under the shared
#' .collect.lock directory so a concurrent merge cannot observe a torn
#' write.  The lock is best-effort — when a publisher already holds it the
#' caller's read/clear result still returns; only the store update skips.
cops_sel_store_patch <- function(node, update_fn) {
  collection_dir <- tryCatch(COPS_COLLECTION_DIR, error = function(e) NULL)
  merged_dir <- tryCatch(COPS_MERGED_DIR, error = function(e) NULL)
  if (is.null(collection_dir) || is.null(merged_dir)) return(invisible(FALSE))
  ipmi_path <- file.path(collection_dir, "ipmi", paste0(node, ".json"))
  snap_path <- file.path(merged_dir, "all.json")
  if (!file.exists(snap_path)) return(invisible(FALSE))

  lock <- file.path(collection_dir, ".collect.lock")
  if (!dir.create(lock, showWarnings = FALSE)) return(invisible(FALSE))
  on.exit(unlink(lock, recursive = TRUE), add = TRUE)
  tryCatch(
    cops_collection_lease_write(lock,
      run_id = sprintf("sel-%s-%s", node,
                       format(Sys.time(), "%Y%m%d%H%M%OS3", tz = "UTC")),
      phase = "publish", source = "sel", origin = "interactive"),
    error = function(e) NULL)

  # Merged snapshot node — what the drawer, cache reader, and Hardware
  # Issues all consume.
  snap <- tryCatch(jsonlite::fromJSON(snap_path, simplifyVector = FALSE),
                   error = function(e) NULL)
  nodes <- snap$nodes %||% snap$data$nodes
  if (!is.list(nodes)) return(invisible(FALSE))
  canon <- names(nodes)[tolower(names(nodes)) == tolower(node)]
  if (!length(canon)) {
    # Resolve against explicit recorded names only — inventory key,
    # hostname, ssh_host, slurm_name.  No string transforms.
    for (k in names(nodes)) {
      nd <- nodes[[k]]
      name_fields <- c(k, nd$hostname, nd$ssh_host, nd$slurm_name, nd$node)
      names_on_record <- tolower(vapply(name_fields,
        function(v) cops_or_dash(v, ""), character(1)))
      if (tolower(node) %in% names_on_record) { canon <- k; break }
    }
  }
  if (!length(canon)) return(invisible(FALSE))
  canon <- canon[1L]

  old_sel <- snap$nodes[[canon]]$sel %||% snap$data$nodes[[canon]]$sel %||% list()
  sel_rec <- update_fn(old_sel)

  # Per-domain record — the merge cycle reads it back on the next sweep.
  if (file.exists(ipmi_path)) {
    ipmi_rec <- tryCatch(jsonlite::fromJSON(ipmi_path, simplifyVector = FALSE),
                         error = function(e) NULL)
    if (is.list(ipmi_rec)) {
      ipmi_rec$sel <- sel_rec
      tryCatch(cops_write_json_atomic(ipmi_rec, ipmi_path),
               error = function(e) NULL)
    }
  }

  if (!is.null(snap$nodes)) snap$nodes[[canon]]$sel <- sel_rec
  if (!is.null(snap$data$nodes)) snap$data$nodes[[canon]]$sel <- sel_rec
  bmc <- snap$nodes[[canon]]$bmc %||% snap$data$nodes[[canon]]$bmc
  if (is.list(bmc)) {
    bmc$sel_count <- length(sel_rec$events %||% list())
    if (!is.null(snap$nodes)) snap$nodes[[canon]]$bmc <- bmc
    if (!is.null(snap$data$nodes)) snap$data$nodes[[canon]]$bmc <- bmc
  }
  tryCatch(cops_write_json_atomic(snap, snap_path), error = function(e) NULL)
  invisible(TRUE)
}

#' Publish one node's normalized SEL record into the collection store —
#' a full record replacement through cops_sel_store_patch().
cops_sel_store_publish <- function(node, data) {
  if (is.null(data) || !is.list(data)) return(invisible(FALSE))
  events <- data$events %||% list()
  sel_rec <- list(
    status = cops_or_dash(data$status, "ok"),
    entries = length(events),
    critical = sum(vapply(events, function(e)
      identical(e$severity, "Critical"), logical(1))),
    warning = sum(vapply(events, function(e)
      identical(e$severity, "Warning"), logical(1))),
    events = events,
    raw = cops_or_dash(data$raw, ""),
    source = cops_or_dash(data$source, "sel_service"),
    source_type = cops_or_dash(data$source_type, "agent"),
    transport = cops_or_dash(data$transport, "local_ipmi"),
    source_label = cops_or_dash(data$source_label, "AGENT"),
    collected_at = cops_or_dash(data$collected_at, cops_timestamp()),
    fresh = TRUE,
    bounded = TRUE, window = 50L, count = length(events))
  invisible(cops_sel_store_patch(node, function(old) sel_rec))
}

#' Mark the stored SEL record without touching its events.  Used when a
#' clear executed but verification could not prove the outcome — the
#' previous event list is kept (never a fabricated empty SEL) and the
#' record is stamped sel_state/verification markers for the UI.
cops_sel_store_mark <- function(node, fields) {
  invisible(cops_sel_store_patch(node, function(old) modifyList(old, fields)))
}

#' CopsSelService.read — FreeIPMI OOB-primary SEL read with agent fallback.
#'
#' Transport order is a site control: site$sel_source / COPS_SEL_SOURCE is
#' "oob_first" (default — `ipmi-sel` OOB read first, legacy agent lane as
#' fallback), "agent_first" (legacy order), "oob_only" or "agent_only".
#' Remote RMCP+ sessions have bounded timeouts, which is why OOB leads
#' for explicit operator reads.  `agent_read`/`oob_read` are injectable
#' so tests exercise the full decision tree without an agent, a BMC, or
#' FreeIPMI.  The returned data carries
#' source_type/transport/source_label provenance either way; a dual
#' failure preserves both attempts under data$diagnostics.
cops_svc_sel_read <- function(node, actor = "", use_cache = TRUE,
                              agent_read = NULL, oob_read = NULL,
                              publish = TRUE) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))

  if (isTRUE(use_cache)) {
    cached <- cops_cached_sel(node)
    if (!is.null(cached)) return(cached)
  }

  if (is.null(agent_read)) {
    agent_read <- function(n) cops_collect_sel(n, use_cache = FALSE)
  }
  if (is.null(oob_read)) {
    oob_read <- function(n) cops_oob_sel_list(n, actor = actor)
  }

  # Source order is a site control (site$sel_source / COPS_SEL_SOURCE):
  # oob_first (default) — FreeIPMI OOB first, agent in-band fallback;
  # agent_first — legacy order; oob_only / agent_only pin one transport.
  # An OOB permission denial or a missing BMC endpoint is a normal
  # fallback trigger under the *_first orders (only *_only is terminal).
  src <- tolower(trimws(cops_or_dash(
    tryCatch(cops_site()$sel_source, error = function(e) ""), "oob_first")))
  if (!src %in% c("oob_first", "agent_first", "oob_only", "agent_only")) {
    src <- "oob_first"
  }
  order <- switch(src,
    oob_first   = c("oob", "agent"),
    agent_first = c("agent", "oob"),
    oob_only    = "oob",
    agent_only  = "agent")
  # Retired transport: under oob_collection=enabled the agent in-band lane
  # no longer runs — BMC data comes only from FreeIPMI OOB sessions.  The
  # agent legs remain selectable in "shadow"/"disabled" for the migration
  # window only.
  if (exists("cops_oob_collection_mode", mode = "function") &&
      identical(cops_oob_collection_mode(), "enabled")) {
    order <- "oob"
  }

  meta <- list(agent = list(source = "agent", transport = "local_ipmi",
                            label = "AGENT", err_status = "agent_read_failed"),
               oob   = list(source = "oob", transport = "freeipmi_oob",
                            label = "OOB FreeIPMI",
                            err_status = "oob_unavailable"))
  readers <- list(agent = agent_read, oob = oob_read)
  stamp <- list(agent = function(r)
    cops_sel_stamp_source(r, "agent", "local_ipmi", "AGENT"),
                oob = function(r)
    cops_sel_stamp_source(r, "oob", "freeipmi_oob", "OOB FreeIPMI"))

  attempts <- list()
  first_err <- NULL
  for (leg in order) {
    res <- tryCatch(readers[[leg]](node), error = function(e)
      cops_error(meta[[leg]]$err_status, conditionMessage(e)))
    if (isTRUE(res$ok)) {
      # A healthy empty SEL is a real answer — never a fallback trigger.
      res <- stamp[[leg]](res)
      if (!is.null(first_err)) {
        res$data$fallback_from <- cops_or_dash(first_err$status, "failed")
      }
      if (isTRUE(publish)) cops_sel_store_publish(node, res$data)
      return(res)
    }
    attempts[[leg]] <- list(error = cops_or_dash(res$error$status, "failed"),
                            message = cops_or_dash(res$error$message, ""))
    if (is.null(first_err)) first_err <- res$error
  }

  cops_error("sel_unavailable", "SEL unavailable",
    detail = sprintf("%s",
      paste(vapply(order, function(leg) sprintf("%s: %s",
        leg, cops_or_dash(attempts[[leg]]$message,
                          sprintf("%s read failed", leg))), character(1)),
        collapse = " | ")),
    data = list(diagnostics = list(
      primary = c(list(source = meta[[order[1]]]$source,
                       transport = meta[[order[1]]]$transport),
                  attempts[[order[1]]]),
      fallback = if (length(order) > 1)
        c(list(source = meta[[order[2]]]$source,
               transport = meta[[order[2]]]$transport),
          attempts[[order[2]]]) else NULL)))
}

#' CopsSelService.clear — destructive SEL clear through exactly one provider.
#'
#' Agent clear is attempted first (it archives evidence, POSTs the agent
#' /api/v1/sel/clear, verifies, and re-reads).  The OOB `ipmi-sel --clear`
#' control op runs only when the agent definitively never executed —
#' offline, unreachable, or unsupported (retired agents always report
#' unsupported, making OOB the effective clear path).  An authorization
#' denial is terminal: no fallback.  After a successful fallback clear,
#' ONE read refreshes the published state.
cops_svc_sel_clear <- function(node, actor = "", request_id = "",
                               agent_clear = NULL, oob_clear = NULL,
                               read = NULL) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))

  if (is.null(agent_clear)) agent_clear <- function(n) cops_collect_sel_clear(n)
  if (is.null(oob_clear)) oob_clear <- function(n)
    cops_oob_sel_clear(n, actor = actor, request_id = request_id)
  if (is.null(read)) read <- function(n)
    cops_svc_sel_read(n, actor = actor, use_cache = FALSE)

  # Under oob_collection=enabled the agent in-band clear path is retired:
  # SEL clear is an OOB control-plane operation only (ipmi-sel --clear via
  # the FreeIPMI adapter) — the managed node's OS is never involved.
  agent_retired <- exists("cops_oob_collection_mode", mode = "function") &&
    identical(cops_oob_collection_mode(), "enabled")
  agent_res <- if (agent_retired) {
    cops_error("agent_offline",
               "agent in-band SEL clear is retired — OOB control plane only")
  } else {
    tryCatch(agent_clear(node), error = function(e)
      cops_error("agent_clear_failed", conditionMessage(e)))
  }
  if (isTRUE(agent_res$ok)) {
    if (is.list(agent_res$data)) {
      agent_res$data$clear_source <- "agent"
      agent_res$data$clear_executed <- TRUE
      agent_res$data$clear_verified <- TRUE
      agent_res$data$sel_state <- "cleared"
    }
    cops_sel_audit_clear(actor, node, "verified", "agent", request_id,
                         executed = TRUE, verified = TRUE)
    return(agent_res)
  }

  st <- cops_or_dash(agent_res$error$status, "")
  if (!st %in% COPS_SEL_CLEAR_FALLBACK_OK) {
    # The agent was reached — authorization denied, archive failed, the clear
    # command failed, verification failed, or the request timed out after
    # possibly executing.  Never run a second destructive clear.
    if (is.null(agent_res$data)) agent_res$data <- list()
    agent_res$data$fallback_skipped <- "agent_reached"
    unverified <- st %in% c("timeout", "verification_failed",
                            "clear_unverified")
    if (unverified) {
      # The clear may have executed — mark the stored record honestly,
      # normalize the outcome, and never fabricate an empty SEL.
      agent_res$error$status <- "sel_clear_unverified"
      agent_res$data$clear_executed <- TRUE
      agent_res$data$clear_verified <- FALSE
      agent_res$data$clear_source <- "agent"
      agent_res$data$sel_state <- "unknown_after_clear"
      cops_sel_store_mark(node, list(sel_state = "unknown_after_clear",
                                     clear_executed = TRUE,
                                     clear_verified = FALSE,
                                     clear_source = "agent",
                                     clear_request_id = request_id,
                                     clear_at = cops_timestamp()))
      cops_sel_audit_clear(actor, node, "unverified", "agent", request_id,
                           executed = TRUE, verified = FALSE)
    } else {
      agent_res$data$clear_executed <- FALSE
      agent_res$data$clear_verified <- FALSE
      cops_sel_audit_clear(actor, node, "failed", "agent", request_id,
                           executed = FALSE, verified = FALSE)
    }
    return(agent_res)
  }

  # Agent definitively unavailable → one explicit OOB FreeIPMI clear (the
  # provider archives evidence, journals, and audits internally).
  oob_res <- tryCatch(oob_clear(node), error = function(e)
    cops_error("oob_unavailable", conditionMessage(e)))
  if (!isTRUE(oob_res$ok)) {
    cops_sel_audit_clear(actor, node, "failed", "oob", request_id,
                         executed = FALSE, verified = FALSE)
    return(cops_error("sel_clear_failed", "SEL clear failed",
      detail = sprintf("agent: %s | oob: %s",
        cops_or_dash(agent_res$error$message, "agent clear failed"),
        cops_or_dash(oob_res$error$message, "oob clear failed")),
      data = list(clear_executed = FALSE, clear_verified = FALSE,
                  diagnostics = list(
        primary = list(source = "agent", transport = "local_ipmi",
                       error = st,
                       message = cops_or_dash(agent_res$error$message, "")),
        fallback = list(source = "oob", transport = "freeipmi_oob",
                        error = cops_or_dash(oob_res$error$status, "failed"),
                        message = cops_or_dash(oob_res$error$message, ""))))))
  }

  cops_sel_audit_clear(actor, node, "executed", "oob", request_id,
                       executed = TRUE, verified = FALSE)

  # One post-clear refresh through the same service — it will use OOB again
  # while the agent stays down and switch back to the agent on recovery.
  refreshed <- read(node)
  if (isTRUE(refreshed$ok)) {
    ev <- refreshed$data$events %||% list()
    actionable <- Filter(function(event) {
      text <- paste(cops_or_dash(event$description, ""),
                    cops_or_dash(event$sensor, ""))
      !grepl("log[[:space:]]+area[[:space:]]+(reset|cleared)|sel.*(reset|cleared)",
             text, ignore.case = TRUE)
    }, ev)
    cleared <- length(actionable) == 0L
    refreshed$data$clear_source <- "oob"
    refreshed$data$clear_request_id <- request_id
    refreshed$data$clear_executed <- TRUE
    refreshed$data$clear_verified <- cleared
    if (!cleared) {
      # The clear command executed and verification ran — the log still
      # holds records.  This is an unverified clear: never report success,
      # never retry a second destructive clear.
      cops_sel_audit_clear(actor, node, "unverified", "oob", request_id,
                           executed = TRUE, verified = FALSE)
      return(cops_error("sel_clear_unverified",
        "OOB SEL clear could not be verified",
        sprintf("%d SEL record(s) remained after clear.", length(actionable)),
        data = list(clear_executed = TRUE, clear_verified = FALSE,
                    clear_source = "oob", sel_state = "not_cleared",
                    remaining = length(actionable),
                    diagnostics = list(
                      primary = list(source = "agent", transport = "local_ipmi",
                                     error = st, message = ""),
                      fallback = list(source = "oob", transport = "freeipmi_oob",
                                      error = "verification_failed",
                                      message = sprintf("%d record(s) remained",
                                                        length(actionable)))))))
    }
    refreshed$data$sel_state <- "cleared"
    cops_sel_audit_clear(actor, node, "verified", "oob", request_id,
                         executed = TRUE, verified = TRUE)
    return(refreshed)
  }

  # The clear executed but the verification re-read failed — the outcome is
  # unknown.  Never publish a fabricated empty SEL: the stored record keeps
  # its previous events and is marked unknown_after_clear; never retry.
  cops_sel_store_mark(node, list(sel_state = "unknown_after_clear",
                                 clear_executed = TRUE,
                                 clear_verified = FALSE,
                                 clear_source = "oob",
                                 clear_request_id = request_id,
                                 clear_at = cops_timestamp()))
  cops_sel_audit_clear(actor, node, "unverified", "oob", request_id,
                       executed = TRUE, verified = FALSE)
  cops_error("sel_clear_unverified",
    "OOB SEL clear executed but verification failed",
    sprintf("verification read: %s",
            cops_or_dash(refreshed$error$message, "unavailable")),
    data = list(clear_executed = TRUE, clear_verified = FALSE,
                clear_source = "oob", sel_state = "unknown_after_clear",
                diagnostics = list(
                  primary = list(source = "agent", transport = "local_ipmi",
                                 error = st, message = ""),
                  fallback = list(source = "oob", transport = "freeipmi_oob",
                                  error = cops_or_dash(refreshed$error$status,
                                                       "read_failed"),
                                  message = cops_or_dash(refreshed$error$message,
                                                         "")))))
}

#' Audit one SEL clear outcome distinctly — sel.clear.executed /
#' sel.clear.verified / sel.clear.unverified / sel.clear.failed — with the
#' actor, node, provider, request id, and executed/verified flags.  Never
#' credentials.
cops_sel_audit_clear <- function(actor, node, outcome, provider, request_id,
                                 executed, verified) {
  asset_id <- ""
  if (exists("cops_resolve_asset", mode = "function")) {
    a <- tryCatch(cops_resolve_asset(node, error = function(e) NULL)$asset,
                  error = function(e) NULL)
    if (!is.null(a)) asset_id <- cops_or_dash(a$asset_id, "")
  }
  tryCatch(
    cops_audit_log(sprintf("sel.clear.%s", outcome), target = node,
      result = if (outcome %in% c("executed", "verified")) "ok" else "failed",
      reason = sprintf(paste("provider=%s asset=%s request=%s",
                             "executed=%s verified=%s"),
                       provider, cops_or_dash(asset_id, "-"),
                       cops_or_dash(request_id, "-"),
                       executed, verified),
      actor = actor),
    error = function(e) NULL)
  invisible(TRUE)
}

#' CopsSelService.source_status — which source would serve a read now.
#' Metadata only (agent registry + OOB capability state); no host contact.
cops_svc_sel_source_status <- function(node, actor = "") {
  agent_state <- "unknown"
  if (exists("cops_agent_for_node", mode = "function")) {
    det <- tryCatch(cops_agent_for_node(node), error = function(e) NULL)
    if (!is.null(det$asset)) {
      agent_state <- tryCatch(cops_agent_status_label(det$asset),
                              error = function(e) "unknown")
    }
  }
  oob <- cops_sel_oob_available(node, actor, "oob.sel.read")
  list(agent = agent_state,
       agent_primary = identical(tolower(agent_state), "healthy"),
       oob_fallback = isTRUE(oob$ok),
       oob_reason = if (isTRUE(oob$ok)) "" else oob$error_code)
}
