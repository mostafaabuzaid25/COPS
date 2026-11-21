# =============================================================================
# sel_service.R — CopsSelService: the single SEL boundary (OOB-only)
# =============================================================================
#
# One service owns every SEL read and clear.  There is exactly ONE
# transport: the FreeIPMI out-of-band control plane (`ipmi-sel` over a
# remote RMCP+ session against the verified BMC endpoint, a bound
# credential, and the oob.sel.* permission).  In-band IPMI is RETIRED and
# PURGED — no agent lane, no local driver, no fallback.  A BMC that is
# unreachable on the management network reports an honest failure; nothing
# ever retries through a node OS.
#
#   read(node):    consult the published snapshot first when caching is
#                  on, then ONE explicit OOB read.  A successful read with
#                  ZERO events is a valid result ("SEL EMPTY").
#
#   clear(node):   exactly one OOB `ipmi-sel --clear` control op (the
#                  provider archives evidence, journals, and audits), then
#                  ONE verification re-read.  An executed-but-unprovable
#                  clear is reported UNVERIFIED — never a fabricated empty
#                  SEL, never a second destructive clear.
#
#   source_status(node): OOB availability for the node/actor (metadata).
#
# Successful reads publish the normalized SEL record into the collection
# store (collection/ipmi/<node>.json + merged/all.json) with source/transport
# provenance — the same patch discipline cops-sel-live uses — so the Node
# SEL tab and the Hardware Issues workspace consume identical data.
#
# The OOB lane remains a control plane: every SEL read is operator-triggered
# (UI refresh, API call, explicit cops-sel-live fan-out) — there is no
# scheduled SEL sweep — so it never becomes BMC polling or telemetry.
# =============================================================================

#' Stamp a read result with normalized source provenance.
cops_sel_stamp_source <- function(res, source_type, transport, label) {
  if (is.null(res) || !isTRUE(res$ok) || is.null(res$data)) return(res)
  res$data$source_type <- source_type
  res$data$transport <- transport
  res$data$source_label <- label
  res
}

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
    partial = isTRUE(data$partial),
    source = cops_or_dash(data$source, "sel_service"),
    source_type = cops_or_dash(data$source_type, "oob"),
    transport = cops_or_dash(data$transport, "freeipmi_oob"),
    source_label = cops_or_dash(data$source_label, "OOB FreeIPMI"),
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

#' CopsSelService.read — one explicit SEL read over the FreeIPMI OOB
#' control plane.  No agent lane exists; an OOB failure is terminal and
#' honest.  `oob_read` is injectable so tests exercise the contract
#' without a BMC or FreeIPMI.  The returned data carries
#' source_type/transport/source_label provenance; a failure preserves the
#' attempt under data$diagnostics.
cops_svc_sel_read <- function(node, actor = "", use_cache = TRUE,
                              oob_read = NULL, publish = TRUE) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))

  if (isTRUE(use_cache)) {
    cached <- cops_cached_sel(node)
    if (!is.null(cached)) return(cached)
  }

  if (is.null(oob_read)) {
    oob_read <- function(n) cops_oob_sel_list(n, actor = actor)
  }

  res <- tryCatch(oob_read(node), error = function(e)
    cops_error("oob_unavailable", conditionMessage(e)))
  if (isTRUE(res$ok)) {
    # A healthy empty SEL is a real answer — never a failure.
    res <- cops_sel_stamp_source(res, "oob", "freeipmi_oob", "OOB FreeIPMI")
    if (isTRUE(publish)) cops_sel_store_publish(node, res$data)
    return(res)
  }

  cops_error("sel_unavailable", "SEL unavailable",
    detail = cops_or_dash(res$error$message, "OOB SEL read failed"),
    data = list(diagnostics = list(
      primary = list(source = "oob", transport = "freeipmi_oob",
                     error = cops_or_dash(res$error$status, "failed"),
                     message = cops_or_dash(res$error$message, "")))))
}

#' CopsSelService.clear — destructive SEL clear through the single OOB
#' provider.  Exactly one `ipmi-sel --clear` executes per request (the
#' provider archives evidence, journals, and audits internally), then ONE
#' refresh read verifies.  An executed clear whose verification fails is
#' UNVERIFIED — never retried, never reported as success, and the stored
#' record keeps its previous events marked unknown_after_clear.
cops_svc_sel_clear <- function(node, actor = "", request_id = "",
                               oob_clear = NULL, read = NULL) {
  node <- cops_validate_node(node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))

  if (is.null(oob_clear)) oob_clear <- function(n)
    cops_oob_sel_clear(n, actor = actor, request_id = request_id)
  if (is.null(read)) read <- function(n)
    cops_svc_sel_read(n, actor = actor, use_cache = FALSE)

  oob_res <- tryCatch(oob_clear(node), error = function(e)
    cops_error("oob_unavailable", conditionMessage(e)))
  if (!isTRUE(oob_res$ok)) {
    cops_sel_audit_clear(actor, node, "failed", "oob", request_id,
                         executed = FALSE, verified = FALSE)
    return(cops_error("sel_clear_failed", "SEL clear failed",
      detail = cops_or_dash(oob_res$error$message, "OOB clear failed"),
      data = list(clear_executed = FALSE, clear_verified = FALSE,
                  diagnostics = list(
        primary = list(source = "oob", transport = "freeipmi_oob",
                       error = cops_or_dash(oob_res$error$status, "failed"),
                       message = cops_or_dash(oob_res$error$message, ""))))))
  }

  cops_sel_audit_clear(actor, node, "executed", "oob", request_id,
                       executed = TRUE, verified = FALSE)

  # One post-clear refresh through the same OOB read path.
  refreshed <- read(node)
  if (isTRUE(refreshed$ok) && isTRUE(refreshed$data$partial)) {
    refreshed <- cops_error("partial_response",
      "SEL verification response was incomplete", data = refreshed$data)
  }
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
                      primary = list(source = "oob", transport = "freeipmi_oob",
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
                  primary = list(source = "oob", transport = "freeipmi_oob",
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

#' CopsSelService.source_status — OOB availability for this node/actor.
#' Metadata only (endpoint + credential + permission); no BMC contact.
#' The agent lane no longer exists — there is nothing else to report.
cops_svc_sel_source_status <- function(node, actor = "") {
  oob <- cops_sel_oob_available(node, actor, "oob.sel.read")
  list(oob = isTRUE(oob$ok),
       oob_reason = if (isTRUE(oob$ok)) "" else oob$error_code,
       transport = "freeipmi_oob")
}
