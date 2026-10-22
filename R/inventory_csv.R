# =============================================================================
# COPS — racks.csv export / import contract
#
# racks.csv is a CONTROLLED EXPORT of the registry's rack_placements —
# never the authority.  The file is exactly five columns:
#
#   hostname,KH,RU,H,bmc_ip
#
# KH = rack name, RU = top rack unit of the device, H = unit height.
# Only commissioned placements are exported — unplaced assets and
# decommissioned assets never appear.  Imports accept ONLY this header;
# a legacy 8-column file (hostname,rack,ru,height,profile,bmc_ip,
# bmc_user,bmc_check) is rejected with reason "legacy_schema" — run
# bin/cops-inventory-migrate to convert.
#
# Import is all-or-nothing: any error row means nothing is applied.
# =============================================================================

COPS_RACKS_CSV_COLUMNS <- c("hostname", "KH", "RU", "H", "bmc_ip")

COPS_RACKS_CSV_HEADER <- paste(COPS_RACKS_CSV_COLUMNS, collapse = ",")

# Rack-name contract — short shell-friendly labels (KH08, NET-RACK-2 …).
COPS_RACK_NAME_PATTERN <- "^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$"

# ---------------------------------------------------------------------------
# Export
# ---------------------------------------------------------------------------

#' Serialize the placement store to the 5-column racks.csv.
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
      "          NULLIF(a.inventory_name,''), '') AS hostname,",
      " COALESCE(NULLIF(a.agent_bmc_ip,''), a.bmc_ip, '') AS bmc_ip",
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
      bmc_ip = rows$bmc_ip,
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
      lines <- paste(q(df$hostname), q(df$KH), df$RU, df$H,
                     q(df$bmc_ip), sep = ",")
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

# ---------------------------------------------------------------------------
# Import — 5-column contract, all-or-nothing
# ---------------------------------------------------------------------------

#' Read a racks.csv (5-column contract) into the canonical frame shape.
#' Maps KH/RU/H -> rack/ru/height; returns NULL on a header mismatch.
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

#' Import a 5-column racks.csv into rack_placements.
#' dry_run=TRUE (default) validates + reports only.  With dry_run=FALSE the
#' placements are applied inside one transaction through the same
#' per-asset upsert used by the mutate funnel, then inventory_rows is
#' refreshed and the CSV is re-exported.  Any error row => nothing is
#' applied (all-or-nothing).
#'
#' Returns list(ok, rows, placed, unchanged, unmatched=<df>,
#'              ambiguous=<df>, bmc_mismatch=<df>, conflicts=<df>,
#'              errors=<df>, reason, applied).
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
              bmc_mismatch = empty("bmc"), conflicts = empty("confl"),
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
    rep$reason <- if (all(c("hostname", "rack", "ru", "height") %in%
                          names(raw)) && length(names(raw)) >= 8L)
      "legacy_schema" else "bad_header"
    if (identical(rep$reason, "legacy_schema"))
      rep$hint <- paste("Legacy 8-column racks.csv — run",
                        "bin/cops-inventory-migrate to convert it to the",
                        "5-column contract before importing.")
    return(rep)
  }
  rep$rows <- nrow(raw)
  if (!nrow(raw)) return(rep)

  assets <- cops_registry_query(con,
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
            agent_bmc_ip, bmc_ip, asset_kind, lifecycle_state,
            agent_id FROM assets")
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

  # --- asset binding + bmc guard + DB overlap ----------------------------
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
    fb <- trimws(cops_or_dash(raw$bmc_ip[i], ""))
    if (nzchar(fb)) {
      nb <- cops_bmc_ip_normalize(fb)
      ab <- cops_bmc_ip_normalize(cops_or_dash(a$agent_bmc_ip, ""))
      ob <- cops_bmc_ip_normalize(cops_or_dash(a$bmc_ip, ""))
      ok <- !is.na(nb) && ((!is.na(ab) && nb == ab) ||
                             (!is.na(ob) && nb == ob))
      if (!ok) {
        rep$bmc_mismatch <- rbind(rep$bmc_mismatch, data.frame(
          row = i, hostname = hn,
          detail = sprintf("file bmc_ip '%s' != asset BMC '%s'",
                           fb, cops_or_dash(if (!is.na(ab)) ab else ob, "")),
          stringsAsFactors = FALSE))
        valid[i] <- FALSE; next
      }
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
      nrow(rep$bmc_mismatch) || nrow(rep$conflicts)) {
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

  DBI::dbWithTransaction(con, {
    for (p in plan) {
      .cops_placement_set_tx(con, p$asset_id, p$rack, p$ru, p$h,
                             actor, "csv-import", now)
      .cops_lifecycle_set_tx(con, p$asset_id, "commissioned", actor,
                             "racks.csv import", now)
      if (exists(".cops_asset_history_row", mode = "function"))
        tryCatch(.cops_asset_history_row(con, p$asset_id, "commissioned",
          list(hostname = raw$hostname[p$i], rack = p$rack,
               ru = as.character(p$ru), height = as.character(p$h),
               lifecycle_state = "commissioned"),
          actor, "", now), error = function(e) NULL)
    }
  })
  cops_inventory_rows_refresh(con = con, force = TRUE)
  exp <- cops_racks_csv_export(con)
  rep$applied <- TRUE
  rep$csv_exported <- isTRUE(exp$ok)
  rep
}
