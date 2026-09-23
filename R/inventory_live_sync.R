# R/inventory_live_sync.R — racks.csv live-truth synchronization.
#
# FINAL MODEL: racks.csv is the canonical current inventory.  For
# Agent-managed servers the normalized in-band BMC IP (assets.agent_bmc_ip)
# is the one inventory key — never hostname/agent_id/alias/fqdn/slurm.
#
#   live agent rows ──(normalized BMC key)──> upsert into racks.csv
#
# Live truth owns hostname / bmc_ip / profile; the operator owns
# rack / ru / height / bmc_user / bmc_check.  Offline rows are preserved
# byte-for-byte.  Live agents with no matching row are appended with blank
# placement ("Not placed" is a row property, not a state machine).
#
# Sync is LOCAL: registry + file only — no network calls, no fleet job.
# Writes are coalesced (dirty mark + interval), content-compared (no mtime
# churn when equivalent), single-backup (.prev) and atomic (temp+rename).

.cops_inv_sync <- new.env(parent = emptyenv())
.cops_inv_sync$dirty <- FALSE
.cops_inv_sync$last_run <- as.POSIXct(0, origin = "1970-01-01", tz = "UTC")
COPS_INV_SYNC_MIN_INTERVAL <- 30  # seconds between real sync passes

#' Dirty marks must survive process boundaries: production heartbeats are
#' applied by the Python edge hot path and drained in a different
#' cops-collect process than the one running cops_inventory_maintenance.
#' The durable mark is a stamp file beside racks.csv whose mtime is
#' compared with the canonical file — a mark covered by a later write
#' is already satisfied; a failed pass keeps the mark for retry.
cops_inv_dirty_path <- function(path = NULL) {
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  if (!nzchar(path)) "" else paste0(path, ".live-dirty")
}

#' Mark inventory dirty — cheap, idempotent.  Called by heartbeat/enroll/
#' profile-change paths; the maintenance tick folds it into one write.
cops_inventory_live_dirty <- function(path = NULL) {
  .cops_inv_sync$dirty <- TRUE
  dp <- cops_inv_dirty_path(path)
  if (nzchar(dp)) tryCatch({
    if (!file.exists(dp)) file.create(dp) else Sys.setFileTime(dp, Sys.time())
  }, error = function(e) NULL)
  invisible(TRUE)
}

#' TRUE when a durable dirty mark is pending — the stamp exists and is
#' newer than (or same-second as) the canonical file's last write.
cops_inventory_live_dirty_pending <- function(path = NULL) {
  dp <- cops_inv_dirty_path(path)
  if (!nzchar(dp) || !file.exists(dp)) return(FALSE)
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  d <- suppressWarnings(file.mtime(dp))
  c <- suppressWarnings(file.mtime(path))
  is.finite(d) && (is.na(c) || d >= c)
}

#' Live agents keyed by normalized BMC IP.
#'
#' Only agents that pass cops_inventory_agent_live() (enrolled, not
#' revoked/pending/offline, fresh heartbeat) participate, and only when
#' they reported a usable in-band BMC address.  When two live agents claim
#' the same normalized BMC the freshest heartbeat wins; the collision is
#' recorded as a sync-integrity diagnostic — never an identity workflow.
#'
#' Returns list(map = <name-keyed env of agent row lists>,
#'             collisions = data.frame(bmc_ip, kept, dropped)).
cops_inventory_live_by_bmc <- function(assets = NULL) {
  if (is.null(assets)) {
    assets <- tryCatch({
      con <- cops_registry_db(); cops_registry_init(con)
      on.exit(cops_registry_close(con))
      cops_registry_list_assets(con = con)
    }, error = function(e) NULL)
  }
  live_by <- new.env(parent = emptyenv())
  collisions <- list()
  if (!is.null(assets) && nrow(assets)) {
    for (i in seq_len(nrow(assets))) {
      a <- as.list(assets[i, , drop = FALSE])
      if (!cops_inventory_agent_live(a)) next
      nbmc <- cops_bmc_ip_normalize(a$agent_bmc_ip)
      if (is.na(nbmc)) next
      prev <- live_by[[nbmc]]
      if (!is.null(prev)) {
        # Freshest heartbeat is the current live observation.
        cur_t <- suppressWarnings(as.POSIXct(
          cops_registry_str(a$last_seen), tz = "UTC",
          format = "%Y-%m-%dT%H:%M:%SZ"))
        prev_t <- suppressWarnings(as.POSIXct(
          cops_registry_str(prev$last_seen), tz = "UTC",
          format = "%Y-%m-%dT%H:%M:%SZ"))
        if (!is.na(cur_t) && !is.na(prev_t) && cur_t <= prev_t) {
          collisions[[length(collisions) + 1L]] <- list(
            bmc_ip = nbmc,
            kept = cops_registry_str(prev$asset_id),
            dropped = cops_registry_str(a$asset_id))
          next
        }
        collisions[[length(collisions) + 1L]] <- list(
          bmc_ip = nbmc,
          kept = cops_registry_str(a$asset_id),
          dropped = cops_registry_str(prev$asset_id))
      }
      live_by[[nbmc]] <- a
    }
  }
  list(map = live_by,
       collisions = if (length(collisions))
         do.call(rbind, lapply(collisions, as.data.frame,
                               stringsAsFactors = FALSE))
       else NULL)
}

#' Read racks.csv as a raw canonical frame (file columns only, all
#' character, no derivation).
cops_inventory_csv_read <- function(path) {
  if (!nzchar(path) || !file.exists(path)) {
    return(as.data.frame(setNames(
      replicate(length(COPS_INVENTORY_FILE_COLUMNS), character(0),
                simplify = FALSE),
      COPS_INVENTORY_FILE_COLUMNS), stringsAsFactors = FALSE))
  }
  frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                             colClasses = "character", check.names = FALSE),
                    error = function(e) NULL)
  if (is.null(frame)) return(NULL)
  if (!"hostname" %in% names(frame) && "device" %in% names(frame))
    frame$hostname <- frame$device
  for (col in COPS_INVENTORY_FILE_COLUMNS)
    if (!col %in% names(frame)) frame[[col]] <- ""
  frame[is.na(frame)] <- ""
  frame[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
}

#' Serialize a canonical frame exactly as the writer emits it — the
#' content-equivalence key used to skip no-op writes.
cops_inventory_csv_text <- function(frame) {
  con <- textConnection("txt", "w", local = TRUE)
  on.exit(close(con))
  write.csv(frame, con, row.names = FALSE, quote = FALSE, na = "")
  paste(txt, collapse = "\n")
}

#' THE inventory sync: live agents upsert into racks.csv by normalized
#' BMC key.  Local only — never a network call.
#'
#' dry_run = TRUE returns the full report without touching the file.
cops_inventory_live_sync <- function(path = NULL, dry_run = FALSE,
                                     assets = NULL) {
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  if (!nzchar(path)) return(NULL)
  frame <- cops_inventory_csv_read(path)
  if (is.null(frame)) return(NULL)

  live <- cops_inventory_live_by_bmc(assets)
  live_by <- live$map
  report <- list(
    path = path,
    dry_run = isTRUE(dry_run),
    rows = nrow(frame),
    live_agents = length(ls(live_by)),
    matched = 0L, hostname_updated = 0L, profile_updated = 0L,
    bmc_normalized = 0L, appended = 0L, offline_preserved = 0L,
    collisions = live$collisions,
    hostname_bound = character(0),
    dup_merged = character(0),
    append_skipped = character(0),
    appended_hosts = character(0),
    changed_rows = character(0),
    changed = FALSE)

  consumed <- new.env(parent = emptyenv())
  if (nrow(frame)) {
    for (i in seq_len(nrow(frame))) {
      nbmc <- cops_bmc_ip_normalize(frame$bmc_ip[i])
      if (is.na(nbmc)) { report$offline_preserved <- report$offline_preserved + 1L; next }
      a <- live_by[[nbmc]]
      if (is.null(a)) {
        # Valid BMC, no live agent — offline/manual row: sacred.
        if (nzchar(frame$bmc_ip[i]) && !identical(frame$bmc_ip[i], nbmc)) {
          # Normalization-only fix-up is still a live-sync no-op for
          # offline rows: keep the file exactly as authored.
        }
        report$offline_preserved <- report$offline_preserved + 1L
        next
      }
      consumed[[nbmc]] <- TRUE
      report$matched <- report$matched + 1L
      # Live identity: agent's own hostname (OS first, then inventory).
      hn <- cops_registry_str(a$os_hostname)
      if (is.na(hn) || !nzchar(hn)) hn <- cops_registry_str(a$inventory_name)
      if (!is.na(hn) && nzchar(hn) && !identical(frame$hostname[i], hn)) {
        frame$hostname[i] <- hn
        report$hostname_updated <- report$hostname_updated + 1L
        report$changed_rows <- c(report$changed_rows, hn)
      }
      # Live profile: final resolved agent profile, normalized; never the
      # `auto` policy token and never blank over an existing cell.
      prof <- cops_profile_normalize(cops_registry_str(a$profile))
      if (!is.na(prof) && nzchar(prof) && prof != "auto" &&
          !identical(tolower(frame$profile[i]), prof)) {
        frame$profile[i] <- prof
        report$profile_updated <- report$profile_updated + 1L
      }
      if (!identical(frame$bmc_ip[i], nbmc)) {
        frame$bmc_ip[i] <- nbmc
        report$bmc_normalized <- report$bmc_normalized + 1L
      }
      # rack/ru/height/bmc_user/bmc_check are never touched — operator-owned.
    }
  }

  # Live agents with no canonical row: append, natural hostname order.
  unmatched <- setdiff(ls(live_by), ls(consumed))

  # Hostname bind: an unmatched live agent whose hostname equals a row
  # with a blank bmc_ip owns that row's live identity — write the agent's
  # normalized BMC into it (live truth owns bmc_ip/hostname/profile;
  # rack/ru/height/bmc_user/bmc_check stay operator-owned).  Without this
  # the append below would create a duplicate hostname, which the
  # inventory_rows UNIQUE index rejects — breaking every refresh.
  if (length(unmatched) && nrow(frame)) {
    keep <- character(0)
    for (nbmc in unmatched) {
      a <- live_by[[nbmc]]
      hn <- cops_registry_str(a$os_hostname)
      if (is.na(hn) || !nzchar(hn)) hn <- cops_registry_str(a$inventory_name)
      if (is.na(hn) || !nzchar(hn)) { keep <- c(keep, nbmc); next }
      lchost <- tolower(trimws(frame$hostname))
      hit <- which(!nzchar(trimws(frame$bmc_ip)) & lchost == tolower(hn))
      if (!length(hit)) { keep <- c(keep, nbmc); next }
      i <- hit[1L]
      frame$hostname[i] <- hn
      frame$bmc_ip[i]   <- nbmc
      prof <- cops_profile_normalize(cops_registry_str(a$profile))
      if (!is.na(prof) && nzchar(prof) && prof != "auto" &&
          !identical(tolower(frame$profile[i]), prof)) {
        frame$profile[i] <- prof
        report$profile_updated <- report$profile_updated + 1L
      }
      consumed[[nbmc]] <- TRUE
      report$matched <- report$matched + 1L
      report$hostname_bound <- c(report$hostname_bound, hn)
      report$changed_rows <- c(report$changed_rows, hn)
    }
    unmatched <- keep
  }

  # Duplicate-hostname heal: earlier sync runs (or hand edits) can leave
  # two rows sharing a hostname — the projection's UNIQUE index on
  # inventory_rows.hostname would then fail every refresh.  Survivor
  # preference: a live-bound row (consumed above), else a row with a
  # non-empty bmc_ip, else the first row.  Operator fields are carried
  # over from a dropped duplicate only where the survivor is blank —
  # placement is never lost.  Audited per merge.
  if (nrow(frame)) {
    repeat {
      lchost <- tolower(trimws(frame$hostname))
      dup <- lchost[nzchar(lchost) & duplicated(lchost)]
      if (!length(dup)) break
      # One merge per iteration — indices are recomputed after every drop
      # so a shrinking frame can never shift later matches.
      for (d in dup[1L]) {
        idx <- which(lchost == d)
        live_i <- idx[vapply(idx, function(i) {
          b <- cops_bmc_ip_normalize(frame$bmc_ip[i])
          !is.na(b) && isTRUE(consumed[[b]])
        }, logical(1))]
        bmc_i <- idx[nzchar(trimws(frame$bmc_ip[idx]))]
        surv <- if (length(live_i)) live_i[1L]
                else if (length(bmc_i)) bmc_i[1L] else idx[1L]
        drop <- setdiff(idx, surv)
        for (f in c("rack", "ru", "height", "bmc_user", "bmc_check")) {
          if (!nzchar(trimws(frame[[f]][surv]))) {
            donor <- drop[nzchar(trimws(frame[[f]][drop]))]
            if (length(donor)) frame[[f]][surv] <- frame[[f]][donor[1L]]
          }
        }
        frame <- frame[-drop, , drop = FALSE]
        report$dup_merged <- c(report$dup_merged, d)
      }
    }
  }

  if (length(unmatched)) {
    rows <- lapply(unmatched, function(nbmc) {
      a <- live_by[[nbmc]]
      hn <- cops_registry_str(a$os_hostname)
      if (is.na(hn) || !nzchar(hn)) hn <- cops_registry_str(a$inventory_name)
      if (is.na(hn)) hn <- ""
      prof <- cops_profile_normalize(cops_registry_str(a$profile))
      if (is.na(prof) || !nzchar(prof) || prof == "auto") prof <- "generic"
      list(hostname = hn, rack = "", ru = "", height = "",
           profile = prof, bmc_ip = nbmc, bmc_user = "", bmc_check = "")
    })
    ord <- order(cops_natural_key(vapply(rows, function(r) r$hostname,
                                         character(1))))
    for (r in rows[ord]) {
      # Never emit a duplicate hostname — the inventory_rows UNIQUE index
      # makes it fatal to every refresh.  Skip and audit instead.
      if (nzchar(r$hostname) &&
          tolower(r$hostname) %in% tolower(trimws(frame$hostname))) {
        report$append_skipped <- c(report$append_skipped, r$hostname)
        next
      }
      frame <- rbind(frame, as.data.frame(r, stringsAsFactors = FALSE))
      report$appended <- report$appended + 1L
      report$appended_hosts <- c(report$appended_hosts, r$hostname)
    }
  }

  # Content-equivalence gate: no churn when nothing changed.
  before <- tryCatch(paste(readLines(path, warn = FALSE), collapse = "\n"),
                     error = function(e) "")
  after <- cops_inventory_csv_text(frame)
  report$changed <- !identical(before, after)
  if (dry_run || !report$changed) return(report)

  # Bounded single backup, then atomic replace.
  tryCatch(file.copy(path, paste0(path, ".prev"), overwrite = TRUE),
           error = function(e) NULL)
  ok <- cops_inventory_write(frame, path)
  report$changed <- isTRUE(ok)
  # Structured audit — silent in the UI, traceable in history.
  for (hn in report$appended_hosts)
    tryCatch(cops_audit_log("inventory_live_row_added", target = hn,
                            result = "ok", actor = "inventory-sync",
                            email = FALSE), error = function(e) NULL)
  if (report$hostname_updated)
    tryCatch(cops_audit_log("inventory_live_hostname_updated",
             target = sprintf("%d rows", report$hostname_updated),
             result = "ok", actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  if (report$profile_updated)
    tryCatch(cops_audit_log("inventory_live_profile_updated",
             target = sprintf("%d rows", report$profile_updated),
             result = "ok", actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  if (length(report$hostname_bound))
    tryCatch(cops_audit_log("inventory_live_hostname_bound",
             target = paste(report$hostname_bound, collapse = ","),
             result = "ok", actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  if (length(report$dup_merged))
    tryCatch(cops_audit_log("inventory_live_dup_merged",
             target = paste(report$dup_merged, collapse = ","),
             result = "integrity", actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  if (length(report$append_skipped))
    tryCatch(cops_audit_log("inventory_live_append_skipped",
             target = paste(report$append_skipped, collapse = ","),
             result = "integrity", actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  if (!is.null(report$collisions))
    tryCatch(cops_audit_log("inventory_live_bmc_collision",
             target = paste(report$collisions$bmc_ip, collapse = ","),
             result = "integrity", actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  report
}

#' Coalesced sync entry point — call freely from heartbeat/enroll/tick
#' paths.  Runs at most one real pass per COPS_INV_SYNC_MIN_INTERVAL and
#' only while dirty (or when forced, e.g. Bulk Edit open / export).
#' Dirty state is durable (stamp file) so marks survive across the
#' collector processes; a failed pass keeps both marks for retry.
cops_inventory_live_sync_maybe <- function(path = NULL, force = FALSE,
                                           min_interval = COPS_INV_SYNC_MIN_INTERVAL) {
  file_dirty <- cops_inventory_live_dirty_pending(path)
  mem_dirty <- isTRUE(.cops_inv_sync$dirty)
  if (!force && !mem_dirty && !file_dirty) return(invisible(FALSE))
  now <- Sys.time()
  # The in-memory throttle applies to same-process bursts; a durable
  # mark from another process is always honoured (one pass per caller).
  if (!force && mem_dirty && !file_dirty &&
      as.numeric(difftime(now, .cops_inv_sync$last_run, units = "secs")) <
      min_interval)
    return(invisible(FALSE))
  res <- tryCatch(cops_inventory_live_sync(path), error = function(e) NULL)
  if (is.null(res)) return(invisible(FALSE))   # keep marks for retry
  .cops_inv_sync$last_run <- now
  .cops_inv_sync$dirty <- FALSE
  dp <- cops_inv_dirty_path(path)
  if (nzchar(dp)) tryCatch(unlink(dp), error = function(e) NULL)
  invisible(isTRUE(res$changed))
}

#' Bounded server-side search of canonical rows that are Not placed —
#' used by the rack placement editor's row picker.  Returns hostname +
#' bmc_ip (display only); identity stays the row's BMC key.
cops_inventory_unplaced_search <- function(q, limit = 20L, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  tryCatch(cops_inventory_rows_refresh(con = con), error = function(e) NULL)
  pat <- gsub("[%_\\\\]", "", tolower(trimws(q %||% "")))
  if (!nzchar(pat)) return(data.frame(hostname = character(0),
                                      bmc_ip = character(0),
                                      stringsAsFactors = FALSE))
  like <- paste0("%", pat, "%")
  DBI::dbGetQuery(con,
    paste0("SELECT hostname, COALESCE(bmc_ip,'') bmc_ip FROM inventory_rows",
           " WHERE COALESCE(rack,'') = ''",
           "   AND (lower(hostname) LIKE ? OR lower(COALESCE(bmc_ip,'')) LIKE ?)",
           " ORDER BY hostname LIMIT ?"),
    params = list(like, like, as.integer(limit)))
}
