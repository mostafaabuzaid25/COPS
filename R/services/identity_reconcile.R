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

#' Content revision of an inventory file (sha256 of bytes), "" when absent.
cops_inventory_revision <- function(path) {
  if (!nzchar(path %||% "") || !cops_fs_exists(path)) return("")
  tryCatch({
    out <- system2("sha256sum", shQuote(path), stdout = TRUE, stderr = FALSE)
    sub("\\s+.*$", "", out[1L])
  }, error = function(e) "")
}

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

  state <- if (!is.null(bind_host)) "racked" else "unracked"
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
  if (!is.null(bind_host)) {
    ups$inventory_name <- bind_host
    ups$in_inventory <- 1L; ups$inventory_present <- 1L
    if (!is.na(agent_bmc)) ups$bmc_ip <- agent_bmc
    # Placement adoption: the registry mirrors the CSV's rack/ru/height —
    # placement is read FROM the operator's file, never written by the
    # agent.
    brow <- which(tolower(trimws(racks$hostname)) == tolower(bind_host) |
                  (!is.na(agent_bmc) & !is.na(bmc_norm) &
                   bmc_norm == agent_bmc))[1L]
    if (!is.na(brow)) {
      for (f in c("rack", "ru", "height")) {
        v <- cops_registry_str(racks[[f]][brow])
        if (!is.na(v) && nzchar(v)) ups[[f]] <- v
      }
    }
    if (identical(cops_registry_str(a$status), "identity_conflict"))
      ups$status <- "healthy"
  } else {
    ups$in_inventory <- 0L; ups$inventory_present <- 0L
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

#' Live agents with no racks.csv placement — the Unracked Assets table.
#' Registry state only; no fake rows are ever created for display.
cops_unracked_assets <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(con, paste0(
    "SELECT asset_id, agent_id, canonical_hostname, os_hostname, fqdn, ",
    "agent_bmc_ip, bmc_ip, status, profile, detected_profile, ",
    "profile_mode, desired_profile, last_seen, agent_version, ",
    "identity_state, inventory_state, last_reconciled_at, ",
    "in_inventory, inventory_present ",
    "FROM assets WHERE agent_id IS NOT NULL AND agent_id != '' ",
    "AND COALESCE(lifecycle_state,'active') != 'retired'"))
  if (!nrow(df)) return(df[0, , drop = FALSE])
  keep <- vapply(seq_len(nrow(df)), function(i) {
    # Contested identities are never "unracked" — they surface as
    # Identity Conflict and fail closed (spec: don't mix unracked/errors).
    if (identical(cops_registry_str(df$identity_state[i]), "conflict"))
      return(FALSE)
    st <- cops_registry_str(df$inventory_state[i])
    if (identical(st, "unracked")) return(TRUE)
    # Not yet reconciled (new column era) — a live agent with no
    # inventory flag still lists as unracked.
    if (!nzchar(st) || is.na(st)) {
      return(!isTRUE(as.integer(df$inventory_present[i] %||% 0L) == 1L) &&
             !isTRUE(as.integer(df$in_inventory[i] %||% 0L) == 1L))
    }
    FALSE
  }, logical(1))
  df <- df[keep, , drop = FALSE]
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

#' Fleet inventory-state counts for the header counters.
cops_inventory_state_counts <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- tryCatch(cops_registry_query(con, paste0(
    "SELECT COALESCE(inventory_state,'') s, ",
    "COALESCE(identity_state,'') i, COUNT(*) n FROM assets ",
    "WHERE agent_id IS NOT NULL AND agent_id != '' ",
    "AND COALESCE(lifecycle_state,'active') != 'retired' ",
    "GROUP BY s, i")), error = function(e) NULL)
  out <- list(racked = 0L, unracked = 0L, conflicts = 0L, retired = 0L)
  if (is.null(df) || !nrow(df)) return(out)
  for (i in seq_len(nrow(df))) {
    n <- as.integer(df$n[i])
    if (identical(df$i[i], "conflict")) out$conflicts <- out$conflicts + n
    if (identical(df$s[i], "racked")) out$racked <- out$racked + n
    if (identical(df$s[i], "unracked")) out$unracked <- out$unracked + n
    if (identical(df$s[i], "retired")) out$retired <- out$retired + n
  }
  out
}
