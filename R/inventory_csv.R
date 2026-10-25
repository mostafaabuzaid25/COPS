# =============================================================================
# COPS — racks.csv export / import contract
#
# racks.csv is a CONTROLLED EXPORT of the registry's rack_placements —
# never the authority.  The file is exactly four columns:
#
#   hostname,KH,RU,H
#
# KH = rack name, RU = top rack unit of the device, H = unit height.
# Only commissioned placements are exported — unplaced assets and
# decommissioned assets never appear.  The operator's BMC address is NOT
# a file field (schema v16): it lives on assets.bmc_ip_assigned and is
# managed through cops_asset_bmc_assign() / POST /api/v1/assets/<id>/bmc.
#
# Imports accept ONLY this header, exactly.  The retired five-column
# contract (hostname,KH,RU,H,bmc_ip) is rejected with reason
# "legacy_5col", the legacy 8-column file with "legacy_schema", and any
# other/extra-column header with "bad_header".  Import binding is
# hostname-only (canonical/os/inventory names + active aliases).
#
# Import is all-or-nothing: any error row means nothing is applied.
#
# Durability (v16): every committed placement mutation records one
# pending row in csv_sync_events inside the same transaction, and
# cops_csv_sync_process() performs the export after commit — retried
# from cops_inventory_maintenance() / bin/cops-inventory-reconcile --sync
# until it lands.  A crashed or failed export can therefore never leave
# the file permanently stale.
# =============================================================================

COPS_RACKS_CSV_COLUMNS <- c("hostname", "KH", "RU", "H")

COPS_RACKS_CSV_HEADER <- paste(COPS_RACKS_CSV_COLUMNS, collapse = ",")

# Rack-name contract — short shell-friendly labels (KH08, NET-RACK-2 …).
COPS_RACK_NAME_PATTERN <- "^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$"

# ---------------------------------------------------------------------------
# Export
# ---------------------------------------------------------------------------

#' Serialize the placement store to the 4-column racks.csv.
#' Deterministic order: rack natural order, RU descending, hostname.
#' Atomic: temp file + rename; the previous file is preserved as
#' `<path>.prev` before the rename.  Returns list(ok, rows, path, error).
cops_racks_csv_export <- function(con = NULL, path = NULL,
                                  backup = TRUE) {
  if (is.null(path) || !nzchar(path))
    path <- if (exists("COPS_RACKS_PATH") && nzchar(COPS_RACKS_PATH))
      COPS_RACKS_PATH else cops_site()$racks_file
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  out <- tryCatch({
    rows <- cops_registry_query(con, paste0(
      "SELECT p.rack, p.ru, p.height,",
      " COALESCE(NULLIF(a.canonical_hostname,''),",
      "          NULLIF(a.os_hostname,''),",
      "          NULLIF(a.inventory_name,''), '') AS hostname",
      " FROM rack_placements p JOIN assets a ON a.asset_id = p.asset_id",
      " WHERE COALESCE(a.lifecycle_state,'') NOT IN",
      "   ('decommissioned','retired','merged')",
      "   AND COALESCE(NULLIF(a.canonical_hostname,''),",
      "                NULLIF(a.os_hostname,''),",
      "                NULLIF(a.inventory_name,''), '') != ''"))
    if (nrow(rows)) {
      # natural rack order -> RU desc -> hostname
      ord <- order(cops_natural_key(rows$rack), -as.numeric(rows$ru),
                   rows$hostname)
      rows <- rows[ord, , drop = FALSE]
    }
    df <- data.frame(
      hostname = rows$hostname,
      KH = rows$rack,
      RU = as.integer(rows$ru),
      H = as.integer(rows$height),
      stringsAsFactors = FALSE, check.names = FALSE)
    dir <- dirname(path)
    if (!file.exists(dir)) dir.create(dir, recursive = TRUE,
                                      showWarnings = FALSE)
    if (backup && file.exists(path)) {
      file.copy(path, paste0(path, ".prev"), overwrite = TRUE)
    }
    tmp <- tempfile("racks-", tmpdir = dir, fileext = ".csv")
    con_w <- file(tmp, open = "wt", encoding = "UTF-8")
    on.exit(close(con_w), add = TRUE)
    writeLines(COPS_RACKS_CSV_HEADER, con_w, useBytes = TRUE)
    if (nrow(df)) {
      # write.csv-safe quoting: quote fields containing , or " or space
      q <- function(x) {
        ifelse(grepl("[,\"' ]", x),
               paste0('"', gsub('"', '""', x), '"'), x)
      }
      lines <- paste(q(df$hostname), q(df$KH), df$RU, df$H, sep = ",")
      writeLines(lines, con_w, useBytes = TRUE)
    }
    close(con_w)
    on.exit()  # disarm the close handler above
    if (dir.exists(path))
      stop("export target ", path, " is a directory")
    if (!file.rename(tmp, path)) {
      # cross-device fallback: copy + unlink — a failed copy must not
      # report success with nothing written.
      ok_cp <- suppressWarnings(file.copy(tmp, path, overwrite = TRUE))
      unlink(tmp)
      if (!isTRUE(ok_cp))
        stop("could not write ", path, " (rename and copy both failed)")
    }
    list(ok = TRUE, rows = nrow(df), path = path)
  }, error = function(e) {
    list(ok = FALSE, rows = 0L, path = path,
         error = conditionMessage(e))
  })
  out
}

#' The exported-text fingerprint — used by live sync to skip no-op
#' rewrites (content equality, not mtime).
cops_racks_csv_text <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  tmp <- tempfile("rackscsv-")
  on.exit(unlink(tmp), add = TRUE)
  res <- cops_racks_csv_export(con, tmp, backup = FALSE)
  if (!isTRUE(res$ok)) return(NULL)
  paste(readLines(tmp, warn = FALSE), collapse = "\n")
}

#' Sanitize an externally-supplied mutation frame: file/CSV input may
#' never create or modify BMC metadata (schema v16 — the artifact carries
#' no BMC column; the repair importer's bmc_* cells are user data, not
#' registry writes).  Each row's bmc_ip/bmc_user/bmc_check is carried
#' forward from the CURRENT canonical frame for the bound hostname;
#' rows that bind nothing get blanks — a new infra asset's BMC identity
#' arrives via heartbeat or cops_asset_bmc_assign(), never the file.
cops_inventory_frame_strip_bmc <- function(frame, current = NULL) {
  bcols <- c("bmc_ip", "bmc_user", "bmc_check")
  for (cl in bcols) if (!cl %in% names(frame)) frame[[cl]] <- ""
  if (is.null(current) || !nrow(current)) {
    for (cl in bcols) frame[[cl]] <- ""
    return(frame)
  }
  # cops_or_dash is scalar-only — vector-normalize the hostname column.
  cur_hn <- tolower(trimws(as.character(current$hostname)))
  cur_hn[is.na(cur_hn)] <- ""
  for (i in seq_len(nrow(frame))) {
    hit <- which(cur_hn == tolower(trimws(
      cops_or_dash(frame$hostname[i], ""))))[1L]
    if (!is.na(hit)) {
      for (cl in bcols)
        frame[[cl]][i] <- cops_or_dash(current[[cl]][hit], "")
    } else {
      for (cl in bcols) frame[[cl]][i] <- ""
    }
  }
  frame
}

# ---------------------------------------------------------------------------
# Import — 4-column contract, all-or-nothing
# ---------------------------------------------------------------------------

<<<<<<< live
=======
#' Read a racks.csv (4-column contract) into the canonical frame shape.
#' Maps KH/RU/H -> rack/ru/height; returns NULL on a header mismatch —
#' a 5-column file (the retired contract) or an 8-column legacy file
#' both fail the identical() check and surface as NULL.
cops_racks_csv_read <- function(path) {
  if (!file.exists(path)) return(NULL)
  df <- tryCatch(utils::read.csv(path, stringsAsFactors = FALSE,
                                 colClasses = "character",
                                 check.names = FALSE),
                 error = function(e) NULL)
  if (is.null(df)) return(NULL)
  if (!identical(names(df), COPS_RACKS_CSV_COLUMNS)) return(NULL)
  df$ru <- df$RU; df$height <- df$H; df$rack <- df$KH
  df
}

>>>>>>> invworktree
#' Import a 4-column racks.csv into rack_placements.
#' dry_run=TRUE (default) validates + reports only.  With dry_run=FALSE the
#' placements are applied inside one transaction through the same
#' per-asset upsert used by the mutate funnel (one csv_sync_events row
#' rides the same commit), then inventory_rows is refreshed and the CSV
#' is re-exported through the outbox drain.  Any error row => nothing is
#' applied (all-or-nothing).
#'
#' The header is EXACTLY `hostname,KH,RU,H` — the retired five-column
#' export (`…,bmc_ip`) is refused with reason "legacy_5col", the
#' 8-column legacy file with "legacy_schema", every other header with
#' "bad_header".  Rows bind by hostname only.
#'
#' Returns list(ok, rows, placed, unchanged, unmatched=<df>,
#'              ambiguous=<df>, conflicts=<df>, errors=<df>,
#'              reason, applied).
cops_racks_csv_import <- function(path, actor = "operator",
                                  dry_run = TRUE, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))

  empty <- function(nm) data.frame(row = integer(0), hostname = character(0),
                                   detail = character(0),
                                   stringsAsFactors = FALSE)
  rep <- list(ok = TRUE, rows = 0L, placed = 0L, unchanged = 0L,
              unmatched = empty("unmatched"), ambiguous = empty("amb"),
              conflicts = empty("confl"),
              errors = empty("err"), applied = FALSE)

  raw <- tryCatch(utils::read.csv(path, stringsAsFactors = FALSE,
                                  colClasses = "character",
                                  check.names = FALSE),
                  error = function(e) NULL)
  if (is.null(raw)) {
    rep$ok <- FALSE; rep$reason <- "unreadable"; return(rep)
  }
  if (!identical(names(raw), COPS_RACKS_CSV_COLUMNS)) {
    rep$ok <- FALSE
    nms <- names(raw)
    if (identical(nms, c("hostname", "KH", "RU", "H", "bmc_ip"))) {
      rep$reason <- "legacy_5col"
      rep$hint <- paste("Retired 5-column racks.csv",
                        "(hostname,KH,RU,H,bmc_ip) — the contract is now",
                        "exactly hostname,KH,RU,H; drop the bmc_ip column",
                        "before importing.")
    } else if (all(c("hostname", "rack", "ru", "height") %in% nms) &&
               length(nms) >= 8L) {
      rep$reason <- "legacy_schema"
      rep$hint <- paste("Legacy 8-column racks.csv — run",
                        "bin/cops-inventory-migrate to convert it to the",
                        "4-column contract before importing.")
    } else {
      rep$reason <- "bad_header"
    }
    return(rep)
  }
  rep$rows <- nrow(raw)
  if (!nrow(raw)) return(rep)

  # Hostname-only binding: the 4-column artifact carries no BMC field.
  assets <- cops_registry_query(con,
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
            asset_kind, lifecycle_state, agent_id FROM assets")
  aliases <- tryCatch(cops_registry_query(con,
    "SELECT asset_id, alias FROM aliases WHERE active = 1"),
    error = function(e) NULL)
  existing <- cops_registry_query(con,
    "SELECT asset_id, rack, ru, height FROM rack_placements")

  err <- function(rep, i, hn, d) {
    rep$errors <- rbind(rep$errors, data.frame(
      row = i, hostname = hn, detail = d, stringsAsFactors = FALSE))
    rep
  }

  # --- per-row structural validation -------------------------------------
  seen_host <- character(0)
  spans <- list()  # per-rack occupancy for in-file overlap detection
  valid <- rep(TRUE, nrow(raw))
  for (i in seq_len(nrow(raw))) {
    hn <- trimws(cops_or_dash(raw$hostname[i], ""))
    rack <- trimws(cops_or_dash(raw$KH[i], ""))
    ru <- suppressWarnings(as.integer(trimws(cops_or_dash(raw$RU[i], ""))))
    h <- suppressWarnings(as.integer(trimws(cops_or_dash(raw$H[i], ""))))
    if (is.na(h)) h <- 1L
    if (!nzchar(hn)) {
      rep <- err(rep, i, hn, "blank hostname"); valid[i] <- FALSE; next
    }
    if (grepl("^KH[0-9]", hn)) {
      rep <- err(rep, i, hn,
                 "hostname looks like a rack placeholder (KH<digits>)")
      valid[i] <- FALSE; next
    }
    if (tolower(hn) %in% tolower(seen_host)) {
      rep <- err(rep, i, hn, "duplicate hostname in file")
      valid[i] <- FALSE; next
    }
    seen_host <- c(seen_host, hn)
    if (!nzchar(rack) || !grepl(COPS_RACK_NAME_PATTERN, rack)) {
      rep <- err(rep, i, hn, sprintf("invalid rack name '%s'", rack))
      valid[i] <- FALSE; next
    }
    if (is.na(ru) || ru < 1L) {
      rep <- err(rep, i, hn, sprintf("invalid RU '%s'",
                                     cops_or_dash(raw$RU[i], "")))
      valid[i] <- FALSE; next
    }
    if (h < 1L || h > ru) {
      rep <- err(rep, i, hn,
                 sprintf("invalid height H=%s for RU=%d", raw$H[i], ru))
      valid[i] <- FALSE; next
    }
    key <- paste0(rack, "\u001f")
    spans[[key]] <- rbind(spans[[key]],
      data.frame(row = i, hostname = hn, lo = ru - h + 1L, hi = ru,
                 stringsAsFactors = FALSE))
  }
  # in-file overlap
  for (key in names(spans)) {
    s <- spans[[key]]
    if (nrow(s) < 2L) next
    for (a in seq_len(nrow(s))) for (b in seq_len(nrow(s))) {
      if (a >= b) next
      if (s$lo[a] <= s$hi[b] && s$lo[b] <= s$hi[a]) {
        rep$conflicts <- rbind(rep$conflicts, data.frame(
          row = s$row[b], hostname = s$hostname[b],
          detail = sprintf("RU range overlaps row %d (%s) in file",
                           s$row[a], s$hostname[a]),
          stringsAsFactors = FALSE))
        valid[s$row[b]] <- FALSE
      }
    }
  }

  # --- asset binding + DB overlap ------------------------------------------
  lc_vec <- function(v) {
    v <- tolower(trimws(as.character(v))); v[is.na(v)] <- ""; v
  }
  match_asset <- function(hn) {
    lhn <- tolower(hn)
    eq <- function(v) { lv <- lc_vec(v); nzchar(lv) & lv == lhn }
    hit <- which(eq(assets$canonical_hostname) | eq(assets$os_hostname) |
                 eq(assets$inventory_name))
    if (!is.null(aliases) && nrow(aliases)) {
      ah <- which(lc_vec(aliases$alias) == lhn)
      if (length(ah)) hit <- unique(c(hit,
        match(aliases$asset_id[ah], assets$asset_id)))
    }
    hit <- hit[!is.na(hit)]
    unique(assets$asset_id[hit])
  }
  plan <- list()  # i -> list(asset_id, rack, ru, h)
  for (i in seq_len(nrow(raw))) {
    if (!valid[i]) next
    hn <- trimws(raw$hostname[i])
    ids <- match_asset(hn)
    if (!length(ids)) {
      rep$unmatched <- rbind(rep$unmatched, data.frame(
        row = i, hostname = hn, detail = "no asset matches hostname",
        stringsAsFactors = FALSE))
      valid[i] <- FALSE; next
    }
    if (length(ids) > 1L) {
      rep$ambiguous <- rbind(rep$ambiguous, data.frame(
        row = i, hostname = hn,
        detail = sprintf("%d assets match hostname", length(ids)),
        stringsAsFactors = FALSE))
      valid[i] <- FALSE; next
    }
    aid <- ids[1]
    a <- assets[assets$asset_id == aid, , drop = FALSE]
    if (tolower(cops_or_dash(a$lifecycle_state, "")) %in%
        COPS_ASSET_LIFECYCLE_PARKED) {
      rep <- err(rep, i, hn,
                 "asset is decommissioned — recommission before placing")
      valid[i] <- FALSE; next
    }
    rack <- trimws(raw$KH[i])
    ru <- as.integer(raw$RU[i]); h <- as.integer(raw$H[i])
    conflict <- cops_placement_conflicts(con, rack, ru, h, aid)
    if (length(conflict)) {
      rep$conflicts <- rbind(rep$conflicts, data.frame(
        row = i, hostname = hn,
        detail = sprintf("RU range overlaps existing placement of %s",
                         paste(conflict, collapse = ",")),
        stringsAsFactors = FALSE))
      valid[i] <- FALSE; next
    }
    plan[[length(plan) + 1L]] <- list(i = i, asset_id = aid, rack = rack,
                                    ru = ru, h = h)
  }

  if (nrow(rep$errors) || nrow(rep$unmatched) || nrow(rep$ambiguous) ||
      nrow(rep$conflicts)) {
    rep$ok <- FALSE
    rep$reason <- "validation_errors"
    return(rep)
  }
  if (!length(plan)) { rep$ok <- TRUE; return(rep) }

  # unchanged detection
  now <- cops_registry_now()
  for (p in plan) {
    ex <- existing[existing$asset_id == p$asset_id, , drop = FALSE]
    if (nrow(ex) && identical(ex$rack[1], p$rack) &&
        as.integer(ex$ru[1]) == p$ru &&
        as.integer(ex$height[1]) == p$h) {
      rep$unchanged <- rep$unchanged + 1L
    } else {
      rep$placed <- rep$placed + 1L
    }
  }
  if (dry_run) return(rep)

  hist_failed <- 0L
  DBI::dbWithTransaction(con, {
    for (p in plan) {
      .cops_placement_set_tx(con, p$asset_id, p$rack, p$ru, p$h,
                             actor, "csv-import", now,
                             queue_event = FALSE)
      .cops_lifecycle_set_tx(con, p$asset_id, "commissioned", actor,
                             "racks.csv import", now,
                             queue_event = FALSE)
      if (exists(".cops_asset_history_row", mode = "function"))
        tryCatch(.cops_asset_history_row(con, p$asset_id, "commissioned",
          list(hostname = raw$hostname[p$i], rack = p$rack,
               ru = as.character(p$ru), height = as.character(p$h),
               lifecycle_state = "commissioned"),
          actor, "", now), error = function(e) {
            hist_failed <<- hist_failed + 1L
            cops_swallow_log("csv import history row", e)
          })
    }
    # One pending outbox event rides this commit — the file can never be
    # left stale by a crashed/failed post-commit export.
    .cops_csv_sync_event_tx(con, cops_csv_sync_path(NULL), actor,
                            "csv-import")
  })
  cops_inventory_rows_refresh(con = con, force = TRUE)
  sync <- cops_csv_sync_process(NULL, con = con, allow_empty = TRUE)
  rep$applied <- TRUE
  rep$csv_exported <- isTRUE(sync$ok)
<<<<<<< live
  rep$history_failed <- hist_failed
=======
>>>>>>> invworktree
  rep
}

# ---------------------------------------------------------------------------
# Durable CSV-sync outbox (schema v16)
# ---------------------------------------------------------------------------

#' Events still 'processing' after this many seconds were orphaned by a
#' crashed writer — the next drain re-claims them instead of wedging.
COPS_CSV_SYNC_STALE_S <- 120L

#' Drain the durable racks.csv outbox for `path` (canonical by default).
#'
#' Claim: every pending/failed event for this path (plus processing rows
#' older than `stale_s`) flips to 'processing' with attempts+1 inside one
#' DB transaction — the mark is durable, so a crash mid-export is never a
#' lost event.  Converge: the exported text is content-compared to the
#' file and written only when different (or missing).  Settle: EVERY
#' claimed row is finished with its own per-id UPDATE — success marks
#' 'done' + processed_at, failure marks 'failed' + last_error, and a
#' deferred export (the empty-placement guard below) returns the rows to
#' 'pending' without consuming their attempts.  Events for OTHER paths
#' are never touched.
#'
#' Idempotent: re-processing a converged path is a file read + text
#' compare; repeated claims after a failure retry the same export.
#'
#' allow_empty = FALSE is the automatic-pass guard: an empty placement
#' set is never exported over a file that still places devices (a torn
#' pre-v16 migration state, not an operator clear).  Explicit operator
#' writes (funnel, import, --sync) pass allow_empty = TRUE.
#'
#' `lock` = take the inventory file lock first (default TRUE — use
#' FALSE only from callers already inside cops_inventory_lock).
#' Returns list(ok, exported, current, events, error, deferred).
cops_csv_sync_process <- function(path = NULL, con = NULL, lock = TRUE,
                                  allow_empty = FALSE,
                                  stale_s = COPS_CSV_SYNC_STALE_S) {
  path <- cops_csv_sync_path(path)
  if (is.na(path) || !nzchar(path))
    return(list(ok = FALSE, exported = FALSE, current = FALSE,
                events = 0L, deferred = FALSE,
                error = "no racks.csv path", path = ""))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  res <- list(ok = FALSE, exported = FALSE, current = FALSE,
              events = 0L, deferred = FALSE, error = "", path = path)

  lk <- NULL
  if (isTRUE(lock)) {
    lk <- cops_inventory_lock(path, timeout_s = 5)
    if (is.null(lk)) {
      res$error <- "inventory busy"
      return(res)
    }
  }
  on.exit(if (!is.null(lk)) cops_inventory_unlock(lk), add = TRUE)

  now <- cops_registry_now()
  stale_cut <- format(Sys.time() - stale_s,
                      "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
  # The claim transaction returns the claimed ids — `<<-` inside
  # dbWithTransaction would skip this frame and leak a global.
  claimed <- tryCatch(DBI::dbWithTransaction(con, {
    ids <- cops_registry_query(con,
      "SELECT id FROM csv_sync_events
       WHERE path = ? AND (status IN ('pending','failed')
            OR (status = 'processing'
                AND COALESCE(updated_at,'') < ?))
       ORDER BY id", list(path, stale_cut))$id
    if (length(ids)) {
      cops_registry_exec(con, sprintf(
        "UPDATE csv_sync_events SET status = 'processing',
            attempts = attempts + 1, updated_at = ?
         WHERE id IN (%s)", paste(as.integer(ids), collapse = ",")),
        list(now))
    }
    as.integer(ids)
  }), error = function(e) integer(0))
  res$events <- length(claimed)
  finish <- function(status, err = NULL) {
    if (!length(claimed)) return(invisible(FALSE))
    # NA_character_ binds as SQL NULL — a literal NULL in the params
    # list fails DBI binding and would strand the claim in 'processing'.
    err_v <- if (is.null(err) || !nzchar(cops_or_dash(err, "")))
      NA_character_ else as.character(err)[1]
    proc_v <- if (identical(status, "done"))
      cops_registry_now() else NA_character_
    tryCatch(cops_registry_exec(con, sprintf(
      "UPDATE csv_sync_events SET status = ?, last_error = ?,
          updated_at = ?, processed_at = ?
       WHERE id IN (%s)",
      paste(claimed, collapse = ",")),
      list(status, err_v, cops_registry_now(), proc_v)),
<<<<<<< live
      error = function(e) cops_swallow_log("csv sync finish", e))
=======
      error = function(e) NULL)
>>>>>>> invworktree
    invisible(TRUE)
  }
  release <- function() {
    # Deferred, not failed: hand the claims back to 'pending' and refund
    # the attempt so a guard-deferred pass never ages the events.
    if (!length(claimed)) return(invisible(FALSE))
    tryCatch(cops_registry_exec(con, sprintf(
      "UPDATE csv_sync_events SET status = 'pending',
          attempts = attempts - 1, updated_at = ?
       WHERE id IN (%s)", paste(claimed, collapse = ",")),
<<<<<<< live
      list(cops_registry_now())), error = function(e)
        cops_swallow_log("csv sync release", e))
=======
      list(cops_registry_now())), error = function(e) NULL)
>>>>>>> invworktree
    invisible(TRUE)
  }

  new_text <- cops_racks_csv_text(con)
  if (is.null(new_text)) {
    finish("failed", "export render failed")
    res$error <- "export render failed"
    return(res)
  }
  before <- tryCatch(paste(readLines(path, warn = FALSE), collapse = "\n"),
                     error = function(e) NULL)
  if (!is.null(before) && identical(before, new_text)) {
    finish("done")
    res$ok <- TRUE; res$current <- TRUE
    return(res)
  }
  if (!isTRUE(allow_empty)) {
    # Auto-pass guard: never export an empty placement set over a file
    # that still places devices — defer the events to the next drain.
    n_pl <- tryCatch(as.integer(cops_registry_query(con,
      "SELECT COUNT(*) n FROM rack_placements")$n[1]),
      error = function(e) 0L)
    if (n_pl == 0L && !is.null(before)) {
      file_placed <- tryCatch({
        d <- utils::read.csv(path, stringsAsFactors = FALSE,
                             colClasses = "character",
                             check.names = FALSE)
        rk <- if ("KH" %in% names(d)) d$KH else d$rack
        sum(nzchar(trimws(rk)) & nzchar(trimws(d$hostname)),
            na.rm = TRUE)
      }, error = function(e) 0L)
      if (file_placed > 0L) {
        release()
        res$ok <- FALSE; res$deferred <- TRUE
        res$error <- paste("export deferred — rack_placements is empty",
          "while the file still places devices (pre-migration state)")
        tryCatch(cops_audit_log("inventory_csv_export",
                 target = basename(path), result = "warn",
                 reason = res$error,
                 actor = "csv-sync", email = FALSE),
                 error = function(e) NULL)
        return(res)
      }
    }
  }
  exp <- cops_racks_csv_export(con, path)
  if (isTRUE(exp$ok)) {
    finish("done")
    res$ok <- TRUE; res$exported <- TRUE
    return(res)
  }
  finish("failed", cops_or_dash(exp$error, "unknown"))
  res$error <- cops_or_dash(exp$error, "export failed")
  tryCatch(cops_audit_log("inventory_csv_export",
           target = basename(path), result = "error",
           reason = res$error,
           actor = "csv-sync", email = FALSE), error = function(e) NULL)
  res
}

#' Outbox status for `path` (canonical by default) — the sync badge and
#' the reconcile tool both read this.  `ok` = no pending/failed work.
cops_csv_sync_status <- function(path = NULL, con = NULL) {
  path <- cops_csv_sync_path(path)
  out <- list(ok = TRUE, path = cops_or_dash(path, ""),
              pending = 0L, failed = 0L, processing = 0L, done = 0L,
              last_error = "", last_error_at = "",
              oldest_pending_at = "", last_processed_at = "")
  if (is.na(path) || !nzchar(path)) return(out)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  rows <- tryCatch(cops_registry_query(con,
    "SELECT status, COUNT(*) n FROM csv_sync_events
      WHERE path = ? GROUP BY status", list(path)),
    error = function(e) NULL)
  if (!is.null(rows) && nrow(rows)) {
    for (i in seq_len(nrow(rows))) {
      st <- as.character(rows$status[i])
      if (st %in% c("pending", "failed", "processing", "done"))
        out[[st]] <- as.integer(rows$n[i])
    }
  }
  out$ok <- out$pending == 0L && out$failed == 0L
  last_err <- tryCatch(cops_registry_query(con,
    "SELECT last_error, updated_at FROM csv_sync_events
      WHERE path = ? AND status = 'failed'
      ORDER BY id DESC LIMIT 1", list(path)),
    error = function(e) NULL)
  if (!is.null(last_err) && nrow(last_err)) {
    out$last_error <- cops_or_dash(last_err$last_error[1], "")
    out$last_error_at <- cops_or_dash(last_err$updated_at[1], "")
  }
  pend <- tryCatch(cops_registry_query(con,
    "SELECT MIN(created_at) c FROM csv_sync_events
      WHERE path = ? AND status IN ('pending','failed','processing')",
    list(path)), error = function(e) NULL)
  if (!is.null(pend) && nrow(pend))
    out$oldest_pending_at <- cops_or_dash(pend$c[1], "")
  done <- tryCatch(cops_registry_query(con,
    "SELECT MAX(processed_at) p FROM csv_sync_events
      WHERE path = ? AND status = 'done'", list(path)),
    error = function(e) NULL)
  if (!is.null(done) && nrow(done))
    out$last_processed_at <- cops_or_dash(done$p[1], "")
  out
}
