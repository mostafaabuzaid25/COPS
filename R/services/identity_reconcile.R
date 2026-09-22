# =============================================================================
# R/services/identity_reconcile.R — BMC-IP canonical identity reconciliation
# =============================================================================
#
# Identity model (spec):
#   canonical reconciliation key = normalized BMC IP (`canonical_id` column).
#   The enrolled `agent_id` remains the cert-bound transport identity; the
#   BMC IP is the Agent <-> inventory matching key.
#
#   live agent + racks.csv row on normalized BMC IP  -> RACKED
#   live agent + no matching row                      -> UNRACKED (fully
#     functional: observable, metric-producing, updateable, manageable)
#   contested BMC identity                            -> IDENTITY CONFLICT
#     (fail closed — no automatic mutation)
#
# Agent-reported identity is authoritative for IDENTITY fields only —
# hostname and bmc_ip.  racks.csv identity fields may be auto-corrected by
# THIS service (the single controlled writer); rack/ru/height/placement
# stay operator-owned forever.  Every correction lands in identity_history
# and the audit log.
#
# Write discipline: cops_inventory_identity_commit() is the ONLY automatic
# racks.csv writer — lock dir -> read current revision -> apply ->
# canonical validator -> temp + rename.  Collectors/telemetry stay
# read-only; arbitrary heartbeat code never edits the CSV.

# Per-process reconciliation state (last-seen inventory revision).
.cops_reconcile_env <- new.env(parent = emptyenv())

#' Persistent last-seen racks.csv revision — cops-collect ticks are fresh
#' processes, so the revision watermark lives next to the registry DB.
cops_reconcile_revision_path <- function() {
  file.path(dirname(cops_registry_path()), ".reconcile_racks_rev")
}

cops_reconcile_revision_get <- function() {
  p <- cops_reconcile_revision_path()
  if (!file.exists(p)) return("")
  trimws(paste(readLines(p, warn = FALSE), collapse = ""))
}

cops_reconcile_revision_set <- function(rev) {
  tryCatch(writeLines(as.character(rev %||% ""),
                      cops_reconcile_revision_path()),
           error = function(e) NULL)
  invisible(rev)
}

# --- identity history (audit of automatic corrections) -----------------------

#' Append an identity-correction row.  Every automatic racks.csv identity
#' mutation must land here — never silently mutate identity.
cops_identity_history_write <- function(asset_id, field, old_value,
                                        new_value, source, reason,
                                        job_id = "", con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_registry_exec(con,
    paste0("INSERT INTO identity_history (asset_id, changed_at, field, ",
           "old_value, new_value, source, reason, job_id) ",
           "VALUES (?, ?, ?, ?, ?, ?, ?, ?)"),
    list(asset_id, cops_registry_now(), as.character(field),
         as.character(old_value %||% ""), as.character(new_value %||% ""),
         as.character(source), as.character(reason), as.character(job_id)))
  invisible(TRUE)
}

#' Recent identity-history rows for an asset (newest first).
cops_identity_history <- function(asset_id = NULL, limit = 200L,
                                  con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (!is.null(asset_id)) {
    return(cops_registry_query(con,
      paste0("SELECT * FROM identity_history WHERE asset_id = ? ",
             "ORDER BY id DESC LIMIT ?"), list(asset_id, as.integer(limit))))
  }
  cops_registry_query(con,
    "SELECT * FROM identity_history ORDER BY id DESC LIMIT ?",
    list(as.integer(limit)))
}

# --- controlled racks.csv identity writes ------------------------------------
# cops_inventory_revision / cops_inventory_rows_refresh live in
# R/identity/identity_registry.R — the schema owner, sourced before every
# consumer (including headless contexts without read_models.R).

#' Apply identity-field edits to racks.csv under a lock with revision
#' checking and canonical validation — the ONLY automatic writer.
#'
#' @param edits   list of list(match_bmc= | match_hostname=, field=, value=)
#'               — `field` is restricted to hostname / bmc_ip (identity
#'               fields only; placement is operator-owned forever).
#' @param expected_revision  optional sha256 the caller loaded — a mismatch
#'               aborts (someone else changed the file under us).
#' @return list(ok, revision, applied, skipped, error)
cops_inventory_identity_commit <- function(path, edits, actor,
                                           expected_revision = NULL,
                                           job_id = "") {
  path <- as.character(path %||% "")[1L]
  if (!nzchar(path) || !cops_fs_exists(path))
    return(list(ok = FALSE, applied = 0L, error = "inventory_missing"))
  edits <- Filter(function(e) is.list(e) &&
    as.character(e$field %||% "") %in% c("hostname", "bmc_ip"), edits)
  if (!length(edits))
    return(list(ok = TRUE, applied = 0L, skipped = 0L, revision = ""))

  lock <- paste0(path, ".reconcile.lock")
  if (!dir.create(lock, showWarnings = FALSE))
    return(list(ok = FALSE, applied = 0L, error = "inventory_locked"))
  on.exit(unlink(lock, recursive = TRUE, force = TRUE), add = TRUE)

  rev_before <- cops_inventory_revision(path)
  if (!is.null(expected_revision) && nzchar(expected_revision) &&
      !identical(rev_before, expected_revision)) {
    return(list(ok = FALSE, applied = 0L, error = "revision_mismatch",
                revision = rev_before))
  }

  frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                             colClasses = "character", check.names = FALSE),
                    error = function(e) NULL)
  if (is.null(frame)) return(list(ok = FALSE, applied = 0L,
                                  error = "inventory_malformed"))
  if (!"hostname" %in% names(frame) && "device" %in% names(frame))
    frame$hostname <- frame$device
  for (col in COPS_INVENTORY_FILE_COLUMNS)
    if (!(col %in% names(frame))) frame[[col]] <- ""
  frame <- frame[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  frame[] <- lapply(frame, function(c) { c[is.na(c)] <- ""; c })

  applied <- 0L; skipped <- 0L
  for (e in edits) {
    field <- as.character(e$field); value <- as.character(e$value %||% "")
    rows <- integer(0)
    mb <- cops_bmc_ip_normalize(e$match_bmc %||% "")
    if (!is.na(mb)) {
      rows <- which(vapply(frame$bmc_ip, cops_bmc_ip_normalize,
                           character(1)) == mb)
      rows <- rows[!is.na(rows)]
    } else if (nzchar(cops_or_dash(e$match_hostname, ""))) {
      rows <- which(tolower(trimws(frame$hostname)) ==
                      tolower(trimws(as.character(e$match_hostname))))
    }
    if (!length(rows)) { skipped <- skipped + 1L; next }
    if (length(rows) > 1L) {
      # Duplicate target — contested identity, fail closed (never pick one).
      skipped <- skipped + 1L; next
    }
    old <- frame[[field]][rows]
    if (identical(trimws(old), trimws(value))) { skipped <- skipped + 1L; next }
    frame[[field]][rows] <- value
    applied <- applied + 1L
  }
  if (!applied) {
    return(list(ok = TRUE, applied = 0L, skipped = skipped,
                revision = rev_before))
  }

  # Validation gate: the write may never make the file MORE invalid than it
  # already is.  Identity corrections legitimately repair invalid rows
  # (blank hostname/BMC are themselves hard errors), so the invariant is
  # hard_errors_after <= hard_errors_before — a regression aborts.
  hard_count <- function(v) {
    if (is.null(v)) return(NA_integer_)
    sum(vapply(v$errors, function(e)
      identical(as.character(e$severity %||% "error"), "error"),
      logical(1)))
  }
  hard_before <- hard_count(tryCatch(
    cops_inventory_validate(path), error = function(e) NULL))

  tmp <- tempfile(pattern = ".racks.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.csv(frame, tmp, row.names = FALSE, quote = FALSE, na = "")
  val <- tryCatch(cops_inventory_validate(tmp), error = function(e) NULL)
  hard_after <- hard_count(val)
  if (is.na(hard_after) || is.na(hard_before))
    return(list(ok = FALSE, applied = 0L, error = "validator_unavailable"))
  if (hard_after > hard_before)
    return(list(ok = FALSE, applied = 0L, error = "validation_failed",
                validation_errors = val$errors))
  if (!file.rename(tmp, path))
    return(list(ok = FALSE, applied = 0L, error = "rename_failed"))
  # Keep the inventory_rows read model in sync with the committed write.
  if (exists("cops_inventory_rows_refresh", mode = "function"))
    tryCatch(cops_inventory_rows_refresh(path), error = function(e) NULL)
  list(ok = TRUE, applied = applied, skipped = skipped,
       revision = cops_inventory_revision(path))
}

# --- reconciliation ----------------------------------------------------------

#' Live-agent check for reconciliation — mirrors the fleet liveness rule
#' (heartbeat within the stale horizon, non-terminal status).
cops_reconcile_agent_live <- function(a) {
  status <- tolower(cops_registry_str(a$status) %||% "")
  if (status %in% c("enrollment_pending", "inventory_only", "slurm_only",
                    "revoked", "offline", "retired")) return(FALSE)
  last_seen <- suppressWarnings(as.POSIXct(cops_registry_str(a$last_seen),
                                           format = "%Y-%m-%dT%H:%M:%OSZ",
                                           tz = "UTC"))
  is.na(last_seen) ||
    as.numeric(difftime(Sys.time(), last_seen, units = "secs")) <= 3600
}

#' Reconcile one agent's identity against racks.csv.
#'
#' Order (spec):
#'   normalize agent hostname + BMC IP
#'   find inventory row by BMC IP -> bind, reconcile identity fields,
#'     preserve placement, state = RACKED
#'   else hostname-completion cases (blank BMC row / hostname-only row)
#'   else UNRACKED
#' Contested BMC identity -> IDENTITY CONFLICT, no mutation.
#'
#' Returns a small result list; CSV writes flow through
#' cops_inventory_identity_commit only.  `return_edits` (with
#' write_csv=FALSE) hands the pending edits/history back to the caller —
#' the background identity job batch-commits them once per chunk instead
#' of rewriting the file per node.
cops_reconcile_asset_identity <- function(asset_id, racks = NULL,
                                          path = NULL, con = NULL,
                                          write_csv = TRUE,
                                          return_edits = FALSE,
                                          actor = "agent_reconciliation") {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  a <- cops_registry_get_asset(asset_id, con)
  if (is.null(a)) return(list(state = "unknown"))
  now <- cops_registry_now()

  if (identical(cops_registry_str(a$lifecycle_state), "retired")) {
    cops_registry_upsert_asset(list(
      asset_id = asset_id, inventory_state = "retired",
      last_reconciled_at = now), con)
    return(list(state = "retired"))
  }

  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  agent_bmc <- cops_bmc_ip_normalize(
    a$agent_bmc_ip %||% a$bmc_ip %||% "")
  agent_host <- tolower(trimws(cops_registry_str(
    a$canonical_hostname %||% a$os_hostname) %||% ""))

  # Conflict check FIRST — another live asset claiming the same BMC
  # identity makes every mutation ambiguous (fail closed, spec §8/§46).
  # Stored BMC fields may be unnormalized, so compare canonical forms.
  if (!is.na(agent_bmc)) {
    claimants <- cops_registry_query(con,
      paste0("SELECT asset_id, agent_id, agent_bmc_ip, bmc_ip, ",
             "canonical_id, status, last_seen, lifecycle_state ",
             "FROM assets WHERE asset_id != ? AND agent_id IS NOT NULL ",
             "AND agent_id != '' AND (",
             "COALESCE(agent_bmc_ip,'') != '' OR ",
             "COALESCE(canonical_id,'') != '')"),
      list(asset_id))
    live_other <- 0L
    if (nrow(claimants)) for (i in seq_len(nrow(claimants))) {
      cl <- as.list(claimants[i, , drop = FALSE])
      # A racked row legitimately shares bmc_ip with its bound asset's
      # canonical_id — that's the match target, not a conflict.  Conflict
      # = a DIFFERENT live agent claims the same BMC.
      cl_bmc <- cops_bmc_ip_normalize(cl$agent_bmc_ip %||% "")
      if (!is.na(cl_bmc) && identical(cl_bmc, agent_bmc) &&
          cops_reconcile_agent_live(cl)) {
        live_other <- live_other + 1L
      }
    }
    if (live_other > 0L) {
      cops_registry_upsert_asset(list(
        asset_id = asset_id, identity_state = "conflict",
        status = "identity_conflict",
        last_reconciled_at = now), con)
      return(list(state = "identity_conflict", bmc_ip = agent_bmc))
    }
  }

  if (!nzchar(path) || !cops_fs_exists(path)) {
    # No inventory file — every live agent is unracked.
    state <- if (cops_reconcile_agent_live(a)) "unracked" else NULL
    cops_registry_upsert_asset(Filter(Negate(is.null), list(
      asset_id = asset_id, inventory_state = state,
      identity_state = "clear", last_reconciled_at = now)), con)
    return(list(state = state %||% "unknown"))
  }

  racks <- racks %||% tryCatch(
    read.csv(path, stringsAsFactors = FALSE, colClasses = "character",
             check.names = FALSE), error = function(e) NULL)
  if (is.null(racks)) return(list(state = "unknown"))
  if (!"hostname" %in% names(racks) && "device" %in% names(racks))
    racks$hostname <- racks$device
  for (col in COPS_INVENTORY_FILE_COLUMNS)
    if (!(col %in% names(racks))) racks[[col]] <- ""
  racks[] <- lapply(racks, function(c) { c[is.na(c)] <- ""; c })

  bmc_norm <- vapply(racks$bmc_ip, cops_bmc_ip_normalize, character(1))
  host_l <- tolower(trimws(racks$hostname))

  # --- primary match: BMC IP ---
  bmc_hits <- if (!is.na(agent_bmc))
    which(!is.na(bmc_norm) & bmc_norm == agent_bmc) else integer(0)
  if (length(bmc_hits) > 1L) {
    # One BMC IP on two active rows — contested placement, fail closed.
    cops_registry_upsert_asset(list(
      asset_id = asset_id, identity_state = "conflict",
      status = "identity_conflict", last_reconciled_at = now), con)
    return(list(state = "identity_conflict", reason = "duplicate_bmc_row",
                bmc_ip = agent_bmc))
  }

  edits <- list(); hist <- list(); bind_host <- NULL
  if (length(bmc_hits) == 1L) {
    row <- as.list(racks[bmc_hits, , drop = FALSE])
    bind_host <- trimws(as.character(row$hostname))
    # Hostname authority: agent OS hostname wins over a stale CSV name;
    # blank hostname is filled.  Placement columns are never touched.
    if (nzchar(agent_host) &&
        !identical(tolower(bind_host), agent_host)) {
      edits <- c(edits, list(list(match_bmc = agent_bmc,
                                  field = "hostname",
                                  value = cops_registry_str(
                                    a$canonical_hostname %||%
                                    a$os_hostname))))
      hist <- c(hist, list(list(field = "hostname",
        old = bind_host, new = agent_host,
        reason = "live_agent_authoritative")))
      bind_host <- cops_registry_str(a$canonical_hostname %||%
                                     a$os_hostname)
    }
  } else {
    # --- completion cases on hostname ---
    host_hits <- if (nzchar(agent_host)) which(host_l == agent_host)
                 else integer(0)
    for (hi in host_hits) {
      row_bmc <- bmc_norm[hi]
      if (is.na(row_bmc) && !is.na(agent_bmc)) {
        # Hostname-only row: fill the blank BMC, bind (spec §16).
        edits <- c(edits, list(list(
          match_hostname = racks$hostname[hi], field = "bmc_ip",
          value = agent_bmc)))
        hist <- c(hist, list(list(field = "bmc_ip", old = "",
          new = agent_bmc, reason = "agent_bmc_completes_row")))
        bind_host <- trimws(as.character(racks$hostname[hi]))
        break
      }
      if (!is.na(row_bmc) && !is.na(agent_bmc) &&
          !identical(row_bmc, agent_bmc)) {
        # Same hostname, different BMC: prefer the live agent when the
        # new BMC is unowned; conflict when another live asset owns it.
        # Compare normalized — stored values may be uncanonicalized.
        owner <- cops_registry_query(con,
          paste0("SELECT asset_id, agent_bmc_ip, canonical_id, ",
                 "status, last_seen, lifecycle_state ",
                 "FROM assets WHERE asset_id != ? AND ",
                 "COALESCE(agent_bmc_ip,'') != ''"), list(asset_id))
        owned <- FALSE
        if (nrow(owner)) for (oi in seq_len(nrow(owner))) {
          ob <- cops_bmc_ip_normalize(owner$agent_bmc_ip[oi] %||% "")
          if (!is.na(ob) && identical(ob, row_bmc)) { owned <- TRUE; break }
        }
        if (owned) {
          cops_registry_upsert_asset(list(
            asset_id = asset_id, identity_state = "conflict",
            status = "identity_conflict", last_reconciled_at = now), con)
          return(list(state = "identity_conflict",
                      reason = "bmc_owned_by_other", bmc_ip = agent_bmc))
        }
        edits <- c(edits, list(list(
          match_hostname = racks$hostname[hi], field = "bmc_ip",
          value = agent_bmc)))
        hist <- c(hist, list(list(field = "bmc_ip", old = row_bmc,
          new = agent_bmc, reason = "live_agent_authoritative")))
        bind_host <- trimws(as.character(racks$hostname[hi]))
        break
      }
      if (!is.na(row_bmc) && identical(row_bmc, agent_bmc)) {
        bind_host <- trimws(as.character(racks$hostname[hi])); break
      }
    }
  }

  # One physical machine = one record (spec §23): when the bound row's
  # hostname already resolves to a DIFFERENT asset, that asset is either a
  # hostname-only inventory stub (safe merge into the live agent) or
  # another live agent (contested — fail closed).
  if (!is.null(bind_host)) {
    dup <- tryCatch(cops_registry_alias_lookup(bind_host, con),
                    error = function(e) NULL)
    dup_id <- dup$asset_id %||% NULL
    if (is.null(dup_id)) {
      hit <- tryCatch(cops_registry_find_asset("inventory_name",
                                               bind_host, con),
                      error = function(e) NULL)
      if (length(hit)) dup_id <- hit[[1]]$asset_id
    }
    if (!is.null(dup_id) && !identical(dup_id, asset_id)) {
      dup_a <- cops_registry_get_asset(dup_id, con)
      if (!is.null(dup_a)) {
        if (nzchar(cops_registry_str(dup_a$agent_id))) {
          # Another LIVE agent owns that hostname — contested identity.
          cops_registry_upsert_asset(list(
            asset_id = asset_id, identity_state = "conflict",
            status = "identity_conflict", last_reconciled_at = now), con)
          return(list(state = "identity_conflict",
                      reason = "hostname_owned_by_other",
                      bmc_ip = agent_bmc))
        }
        # Inventory stub — merge into the live agent asset (agent keeps
        # its cert-bound asset_id; the stub is parked, never deleted).
        tryCatch(cops_asset_merge(asset_id, dup_id,
                   evidence = sprintf("bmc_ip=%s", agent_bmc %||% "match"),
                   actor = actor, con = con),
                 error = function(e) NULL)
      }
    }
  }

  # A bound row is only a PLACEMENT when it carries rack+RU — an
  # incomplete row is inventory membership, not a location.
  brow <- NA_integer_
  if (!is.null(bind_host)) {
    brow <- which(tolower(trimws(racks$hostname)) == tolower(bind_host) |
                  (!is.na(agent_bmc) & !is.na(bmc_norm) &
                   bmc_norm == agent_bmc))[1L]
  }
  bind_placed <- !is.na(brow) &&
    !is.na(cops_registry_str(racks$rack[brow])) &&
    nzchar(cops_registry_str(racks$rack[brow])) &&
    !is.na(cops_registry_str(racks$ru[brow])) &&
    nzchar(cops_registry_str(racks$ru[brow]))

  # Placement truth repair (.agents/skills/cops-placement-truth): a valid
  # inventory_rows placement bound to this asset through controlled
  # identity wins over a missed/incomplete binder match (alias-named rows
  # the BMC/hostname matcher cannot claim).  The read model refreshes
  # first — a no-op when the revision is current — so the repair reads the
  # same truth the Unracked surfaces derive.
  placed_row <- NULL
  if (!bind_placed) {
    if (exists("cops_inventory_rows_refresh", mode = "function"))
      tryCatch(cops_inventory_rows_refresh(path, con),
               error = function(e) NULL)
    placed_row <- tryCatch(cops_asset_placement(asset_id, con),
                           error = function(e) NULL)
    if (!is.null(placed_row)) {
      tryCatch(cops_auth_audit_log("inventory_state_repaired",
        actor = actor, result = "ok",
        metadata = list(asset_id = asset_id,
                        bound = placed_row$hostname,
                        rack = placed_row$rack, ru = placed_row$ru,
                        bound_by = placed_row$bound_by,
                        reason = "placement_truth")),
        error = function(e) NULL)
    }
  }
  state <- if (bind_placed || !is.null(placed_row)) "racked" else "unracked"
  # Apply CSV identity edits through the single controlled writer.
  if (length(edits) && isTRUE(write_csv)) {
    res <- cops_inventory_identity_commit(path, edits, actor = actor)
    if (!isTRUE(res$ok)) {
      cops_registry_upsert_asset(list(
        asset_id = asset_id, identity_state = "conflict",
        last_reconciled_at = now), con)
      return(list(state = "conflict_write_failed",
                  error = res$error %||% "commit_failed"))
    }
    for (h in hist) {
      cops_identity_history_write(asset_id, h$field, h$old, h$new,
        source = "agent_reconciliation", reason = h$reason, con = con)
      ev <- switch(h$field,
        hostname = "hostname_corrected",
        bmc_ip = "bmc_ip_corrected",
        "identity_reconciled")
      tryCatch(cops_auth_audit_log(ev,
        actor = actor, result = "ok",
        metadata = list(
          asset_id = asset_id, field = h$field,
          old = h$old, new = h$new, reason = h$reason)), error = function(e) NULL)
    }
  }

  ups <- list(
    asset_id = asset_id,
    inventory_state = state,
    identity_state = "clear",
    last_reconciled_at = now,
    canonical_id = if (!is.na(agent_bmc)) agent_bmc else NULL)
  if (!is.null(bind_host) || !is.null(placed_row)) {
    # In inventory: an identity-bound row (complete or not) or a
    # placement-truth row binds this asset.
    ups$inventory_name <- bind_host %||% placed_row$hostname
    ups$in_inventory <- 1L; ups$inventory_present <- 1L
    if (!is.na(agent_bmc) && !is.null(bind_host)) ups$bmc_ip <- agent_bmc
    # Placement adoption: the registry mirrors the authoritative
    # rack/ru/height — read FROM the operator's file (or its
    # inventory_rows projection), never written by the agent.  Missing
    # cells clear stale mirrors honestly.
    if (!is.null(placed_row)) {
      src <- placed_row
    } else {
      src <- if (!is.na(brow)) list(
        rack = cops_registry_str(racks$rack[brow]),
        ru = cops_registry_str(racks$ru[brow]),
        height = cops_registry_str(racks$height[brow])) else
          list(rack = NA, ru = NA, height = NA)
    }
    for (f in c("rack", "ru", "height")) {
      v <- src[[f]]
      ups[[f]] <- if (!is.na(v) && nzchar(v)) v else ""
    }
    if (identical(cops_registry_str(a$status), "identity_conflict"))
      ups$status <- "healthy"
  } else {
    ups$in_inventory <- 0L; ups$inventory_present <- 0L
    # Honest unrack: stale mirrored placement fields clear so a removed
    # row can not keep the asset looking racked.
    ups$rack <- ""; ups$ru <- ""; ups$height <- ""
    if (identical(cops_registry_str(a$status), "inventory_only"))
      ups$status <- "healthy"
  }
  cops_registry_upsert_asset(ups, con)
  if (state == "racked" &&
      !identical(cops_registry_str(a$inventory_state), "racked")) {
    tryCatch(cops_auth_audit_log("identity_reconciled",
      actor = actor, result = "ok",
      metadata = list(
        asset_id = asset_id, bound = bind_host,
        bmc_ip = agent_bmc %||% "", reason = "bmc_identity_match")), error = function(e) NULL)
  }
  if (state == "unracked" &&
      !identical(cops_registry_str(a$inventory_state), "unracked")) {
    tryCatch(cops_auth_audit_log("unracked_detected",
      actor = "agent_reconciliation", result = "ok",
      metadata = list(
        asset_id = asset_id,
        hostname = cops_registry_str(a$canonical_hostname %||%
                                     a$os_hostname),
        bmc_ip = agent_bmc %||% "")),
      error = function(e) NULL)
  }
  out <- list(state = state, bound = bind_host, bmc_ip = agent_bmc,
              edits = length(edits))
  if (isTRUE(return_edits) && !isTRUE(write_csv)) {
    out$edit_list <- edits
    out$hist_list <- hist
  }
  out
}

#' Reconcile live agents against racks.csv — the refresh-cycle pass.
#' `changed_only` (default) visits just assets updated since their last
#' reconcile — heartbeat/registration dirties an asset via updated_at.
#' Pass `changed_only = FALSE` after an inventory edit or CSV reload so
#' every agent re-matches the new file state.
cops_reconcile_fleet <- function(path = NULL, write_csv = TRUE,
                                 actor = "agent_reconciliation",
                                 changed_only = TRUE, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  racks <- NULL
  if (nzchar(path) && cops_fs_exists(path)) {
    racks <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                               colClasses = "character", check.names = FALSE),
                      error = function(e) NULL)
  }
  sql <- paste0("SELECT asset_id FROM assets WHERE agent_id IS NOT NULL ",
                "AND agent_id != '' AND ",
                "COALESCE(lifecycle_state,'active') != 'retired'")
  if (changed_only) {
    sql <- paste0(sql, " AND (last_reconciled_at IS NULL OR ",
                  "last_reconciled_at = '' OR ",
                  "last_reconciled_at < updated_at)")
  }
  assets <- cops_registry_query(con, sql)
  if (!nrow(assets)) return(invisible(0L))
  n <- 0L
  for (aid in assets$asset_id) {
    res <- tryCatch(
      cops_reconcile_asset_identity(aid, racks = racks, path = path,
                                    con = con, write_csv = write_csv,
                                    actor = actor),
      error = function(e) NULL)
    n <- n + 1L
    # A committed identity edit mutates the file — refresh the shared
    # frame so the next asset matches current CSV state.
    if (isTRUE(write_csv) && is.list(res) &&
        isTRUE(as.integer(res$edits %||% 0L) > 0L)) {
      racks <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                                 colClasses = "character",
                                 check.names = FALSE),
                        error = function(e) racks)
    }
  }
  invisible(n)
}

# --- unracked listing (UI) ----------------------------------------------------

#' Live agents with no valid racks.csv placement — the Unracked Assets
#' table.  Placement is DERIVED through cops_placement_exists_sql() (the
#' same authoritative predicate as /api/v1/assets?scope=unracked): a
#' stale assets.inventory_state can neither hide a placed asset nor
#' unrack one.  No fake rows are ever created for display.
cops_unracked_assets <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  # Read truth, not stale projection — refresh is a no-op when the
  # racks.csv revision is current.
  if (exists("cops_inventory_rows_refresh", mode = "function"))
    tryCatch(cops_inventory_rows_refresh(con = con),
             error = function(e) NULL)
  df <- cops_registry_query(con, paste0(
    "SELECT asset_id, agent_id, canonical_hostname, os_hostname, fqdn, ",
    "agent_bmc_ip, bmc_ip, status, profile, detected_profile, ",
    "profile_mode, desired_profile, last_seen, agent_version, ",
    "identity_state, inventory_state, last_reconciled_at, ",
    "in_inventory, inventory_present ",
    "FROM assets WHERE agent_id IS NOT NULL AND agent_id != '' ",
    "AND COALESCE(lifecycle_state,'active') != 'retired' ",
    "AND COALESCE(identity_state,'') != 'conflict' ",
    "AND NOT ", cops_placement_exists_sql("assets")))
  if (!nrow(df)) return(df[0, , drop = FALSE])
  if (nrow(df)) {
    df$display_name <- vapply(seq_len(nrow(df)), function(i) {
      for (c in c("canonical_hostname", "os_hostname", "fqdn",
                  "agent_id", "asset_id")) {
        v <- cops_registry_str(df[[c]][i])
        if (!is.na(v) && nzchar(v)) return(v)
      }
      "unknown"
    }, character(1))
    df$bmc <- vapply(seq_len(nrow(df)), function(i) {
      cops_or_dash(df$agent_bmc_ip[i] %||% df$bmc_ip[i], "")
    }, character(1))
  }
  df
}

#' Fleet inventory-state counts for the header counters.  `racked` and
#' `unracked` follow the authoritative placement predicate (a stale
#' derivative can not inflate either side); `conflicts` and `retired`
#' still report the stored states.
cops_inventory_state_counts <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (exists("cops_inventory_rows_refresh", mode = "function"))
    tryCatch(cops_inventory_rows_refresh(con = con),
             error = function(e) NULL)
  df <- tryCatch(cops_registry_query(con, paste0(
    "SELECT COALESCE(inventory_state,'') s, ",
    "COALESCE(identity_state,'') i, COUNT(*) n, ",
    "SUM(CASE WHEN ", cops_placement_exists_sql("assets"),
    " THEN 1 ELSE 0 END) placed FROM assets ",
    "WHERE agent_id IS NOT NULL AND agent_id != '' ",
    "AND COALESCE(lifecycle_state,'active') != 'retired' ",
    "GROUP BY s, i")), error = function(e) NULL)
  out <- list(racked = 0L, unracked = 0L, conflicts = 0L, retired = 0L)
  if (is.null(df) || !nrow(df)) return(out)
  for (i in seq_len(nrow(df))) {
    n <- as.integer(df$n[i])
    placed <- as.integer(df$placed[i] %||% 0L)
    if (identical(df$i[i], "conflict")) {
      out$conflicts <- out$conflicts + n
      next
    }
    out$racked <- out$racked + placed
    out$unracked <- out$unracked + (n - placed)
  }
  out
}
