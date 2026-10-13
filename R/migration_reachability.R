# R/migration_reachability.R — pre-teardown reachability evidence capture.
#
# Before a clean-slate reinstall, capture which inventory assets are
# CURRENTLY reachable through trustworthy evidence:
#
#   servers        -> Target Agent heartbeat is LIVE (age <= stale_sec)
#   infrastructure -> fresh SNMP observation in infra_latest
#
# BMC reachability alone never counts as server-OS reachability, and ICMP
# is never the sole classifier.  Output lands under migration/:
#
#   migration/reachability.json     per-asset evidence records
#   migration/racks.reachable.csv   candidate racks.csv for the NEW install
#   migration/racks.excluded.csv    excluded rows + reason + last_seen
#   migration/original-racks.csv    untouched copy of the source inventory
#
# Nothing here modifies the live deployment.

cops_migration_dir <- function() {
  d <- Sys.getenv("COPS_MIGRATION_DIR", "")
  if (nzchar(d)) return(d)
  file.path(getwd(), "migration")
}

#' Freshness of an infra (SNMP) asset from the snapshot-history DB.
#' Returns observed_epoch or NA.
cops_infra_last_seen <- function(asset, db_path = NULL) {
  if (is.null(db_path)) {
    db_path <- tryCatch(cops_snapshot_history_path(), error = function(e) "")
    if (!nzchar(cops_or_dash(db_path, ""))) {
      db_path <- "/var/lib/cops/snapshot-history.sqlite"
    }
  }
  if (!file.exists(db_path)) return(NA_real_)
  con <- tryCatch(DBI::dbConnect(RSQLite::SQLite(), db_path,
                                 flags = RSQLite::SQLITE_RO),
                  error = function(e) NULL)
  if (is.null(con)) return(NA_real_)
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  row <- tryCatch(
    DBI::dbGetQuery(con,
      "SELECT observed_epoch FROM infra_latest WHERE asset = ?1",
      params = list(asset)),
    error = function(e) NULL)
  if (is.null(row) || !nrow(row)) return(NA_real_)
  as.numeric(row$observed_epoch[1])
}

#' Agent liveness for a hostname — Healthy (within stale window) counts as
#' reachable; Stale/Offline/No Agent do not.
cops_migration_agent_state <- function(hostname) {
  if (!exists("cops_resolve_asset", mode = "function")) {
    return(list(state = "no_registry", last_seen = NA))
  }
  a <- tryCatch(cops_resolve_asset(hostname)$asset, error = function(e) NULL)
  if (is.null(a)) return(list(state = "no_agent", last_seen = NA))
  label <- tryCatch(cops_agent_status_label(a), error = function(e) "Unknown")
  last_seen <- tryCatch(cops_registry_time(a$last_seen), error = function(e) NA)
  list(state = label, last_seen = last_seen)
}

#' Build the reachability snapshot for an inventory frame.
#' Returns list(records = list(...), racks_keep = rows, racks_drop = rows).
cops_migration_reachability <- function(inv, now = Sys.time()) {
  infra_classes <- unname(unique(COPS_INFRA_CLASS_MAP))
  stale_sec <- tryCatch(cops_agent_thresholds()$stale_sec,
                        error = function(e) 900)
  snmp_fresh_sec <- tryCatch({
    v <- as.integer(cops_site()$snmp_poll_normal_sec)
    if (is.finite(v) && v > 0) v * 4L else 3600L
  }, error = function(e) 3600L)

  records <- list()
  keep <- rep(TRUE, nrow(inv))
  for (i in seq_len(nrow(inv))) {
    host <- inv$hostname[i]
    prof <- cops_profile_normalize(cops_or_dash(inv$profile[i], ""))
    klass <- cops_or_dash(unname(COPS_INFRA_CLASS_MAP[prof]), "")
    is_infra <- nzchar(klass)

    if (is_infra) {
      epoch <- cops_infra_last_seen(host)
      age <- if (is.na(epoch)) Inf else as.numeric(now) - epoch
      reachable <- is.finite(age) && age <= snmp_fresh_sec
      records[[host]] <- list(
        asset = host, class = cops_or_dash(klass, prof),
        reachable = reachable, source = "snmp",
        last_seen = if (is.finite(epoch))
          format(as.POSIXct(epoch, origin = "1970-01-01", tz = "UTC"),
                 "%Y-%m-%dT%H:%M:%SZ") else "",
        detail = if (reachable) sprintf("SNMP poll %.0fs ago", age)
                 else "no fresh SNMP observation")
      keep[i] <- reachable
    } else {
      ag <- cops_migration_agent_state(host)
      reachable <- identical(ag$state, "Healthy")
      records[[host]] <- list(
        asset = host, class = "server",
        reachable = reachable, source = "agent",
        last_seen = if (inherits(ag$last_seen, "POSIXct"))
          format(ag$last_seen, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC") else "",
        detail = ag$state)
      keep[i] <- reachable
    }
  }
  list(records = records,
       keep = keep,
       excluded = data.frame(
         hostname = inv$hostname[!keep],
         reason = vapply(inv$hostname[!keep], function(h)
           cops_or_dash(records[[h]]$detail, records[[h]]$state %||% ""),
           character(1)),
         last_seen = vapply(inv$hostname[!keep], function(h)
           records[[h]]$last_seen %||% "", character(1)),
         previous_placement = vapply(which(!keep), function(i)
           sprintf("%s U%s", inv$rack[i], inv$ru[i]), character(1)),
         stringsAsFactors = FALSE))
}

#' Capture + write the migration artifacts.  Non-destructive: the live
#' racks.csv is never touched — the reachable candidate goes to
#' migration/racks.reachable.csv for the NEW installation.
cops_migration_capture <- function(inv_path = COPS_RACKS_PATH,
                                   out_dir = cops_migration_dir()) {
  inv <- tryCatch(read.csv(inv_path, stringsAsFactors = FALSE,
                           colClasses = "character", check.names = FALSE),
                  error = function(e) NULL)
  if (is.null(inv)) stop("cannot read inventory: ", inv_path)
  if (!"hostname" %in% names(inv) && "device" %in% names(inv)) {
    inv$hostname <- inv$device
  }
  dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

  res <- cops_migration_reachability(inv)

  jsonlite::write_json(
    list(generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
         source_inventory = inv_path,
         assets = unname(res$records)),
    file.path(out_dir, "reachability.json"), auto_unbox = TRUE, pretty = TRUE)

  file.copy(inv_path, file.path(out_dir, "original-racks.csv"),
            overwrite = TRUE)

  keep_lines <- apply(inv[res$keep, , drop = FALSE], 1L, paste, collapse = ",")
  writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
               keep_lines),
             file.path(out_dir, "racks.reachable.csv"))

  write.csv(res$excluded, file.path(out_dir, "racks.excluded.csv"),
            row.names = FALSE)

  list(ok = TRUE,
       total = nrow(inv),
       reachable = sum(res$keep),
       excluded = nrow(res$excluded),
       out_dir = out_dir)
}
