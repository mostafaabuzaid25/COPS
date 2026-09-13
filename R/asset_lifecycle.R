# R/asset_lifecycle.R — stable asset lifecycle, temporal inventory history,
# and the single active-scope contract.
#
# Responsibilities split:
#   racks.csv        = CURRENT manual inventory (desired state, never history)
#   assets           = durable identity + current state (asset_id keyed)
#   asset_history    = append-only temporal record of every current-state
#                      change (placement, hostname, lifecycle)
#   aliases          = alternate names/routes (one asset, many names)
#
# History is open/closed: a change closes the current row (valid_to = now)
# and inserts a new row (valid_to = NULL).  Time Machine reads the row whose
# [valid_from, valid_to) window contains the queried timestamp.

if (!exists("%||%")) `%||%` <- function(a, b) if (is.null(a)) b else a

# ---------------------------------------------------------------------------
# Temporal asset history
# ---------------------------------------------------------------------------

#' Append a state row: closes the open row for the asset and opens a new
#' one carrying the supplied current state.  `change_type` is one of:
#' commissioned, rack_moved, ru_moved, hostname_changed, profile_changed,
#' removed_from_inventory, retired, recommissioned, agent_hostname_changed,
#' migrated.
cops_asset_history_write <- function(asset_id, change_type,
                                     state = list(), changed_by = "",
                                     job_id = "", con = NULL) {
  if (!nzchar(cops_registry_str(asset_id) %||% "")) return(invisible(FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  now <- cops_registry_now()
  DBI::dbWithTransaction(con, {
    cops_registry_exec(con,
      "UPDATE asset_history SET valid_to = ?
       WHERE asset_id = ? AND valid_to IS NULL", list(now, asset_id))
    cops_registry_exec(con,
      "INSERT INTO asset_history
         (asset_id, valid_from, valid_to, hostname, rack, ru, height,
          profile, bmc_ip, lifecycle_state, change_type, changed_by, job_id)
       VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      list(asset_id, now,
           cops_registry_str(state$hostname),
           cops_registry_str(state$rack),
           cops_registry_str(state$ru),
           cops_registry_str(state$height),
           cops_registry_str(state$profile),
           cops_registry_str(state$bmc_ip),
           cops_registry_str(state$lifecycle_state) %||% "active",
           change_type, changed_by, job_id))
  })
  invisible(TRUE)
}

#' Full history for one asset, oldest first.
cops_asset_history <- function(asset_id, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_registry_query(con,
    "SELECT * FROM asset_history WHERE asset_id = ? ORDER BY valid_from, id",
    list(asset_id))
}

#' Reconstruct the asset state at a UTC timestamp (Time Machine).
#' Returns the open row when `ts` is NULL or in the future.
cops_asset_state_at <- function(asset_id, ts = NULL, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  ts <- ts %||% cops_registry_now()
  if (inherits(ts, "POSIXt"))
    ts <- format(ts, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  df <- cops_registry_query(con,
    "SELECT * FROM asset_history
      WHERE asset_id = ? AND valid_from <= ?
        AND (valid_to IS NULL OR valid_to > ?)
      ORDER BY id DESC LIMIT 1",
    list(asset_id, ts, ts))
  if (!nrow(df)) return(NULL)
  as.list(df[1L, ])
}

#' All asset states at a timestamp — for whole-inventory Time Machine views.
cops_asset_states_at <- function(ts = NULL, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  ts <- ts %||% cops_registry_now()
  if (inherits(ts, "POSIXt"))
    ts <- format(ts, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cops_registry_query(con,
    "SELECT h.* FROM asset_history h
      JOIN (SELECT asset_id, MAX(id) id FROM asset_history
             WHERE valid_from <= ? GROUP BY asset_id) m
        ON m.id = h.id
      WHERE h.valid_to IS NULL OR h.valid_to > ?",
    list(ts, ts))
}

# ---------------------------------------------------------------------------
# Inventory reconciliation — racks.csv is the desired CURRENT state
# ---------------------------------------------------------------------------

#' Reconcile racks.csv into the registry.  Called whenever inventory is
#' (re)loaded: commissions new rows, applies placement changes with history,
#' marks removed rows out-of-inventory (history kept), recommissions retired
#' assets on a strong physical-identity match.
#'
#' racks columns used: hostname, rack, ru, height, profile, bmc_ip (+ any
#' extra identity columns are registered as aliases).
cops_inventory_reconcile <- function(racks = NULL, actor = "inventory",
                                     job_id = "", con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  racks <- racks %||% tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !is.data.frame(racks)) return(invisible(0L))

  present <- tolower(trimws(as.character(racks$hostname %||% character(0))))
  present <- present[nzchar(present) & !is.na(present)]

  for (i in seq_len(nrow(racks))) {
    row <- as.list(racks[i, , drop = FALSE])
    host <- cops_registry_str(row$hostname)
    if (is.na(host) || !nzchar(host)) next
    cops_inventory_apply_row(row, actor = actor, job_id = job_id, con = con)
  }

  # Assets flagged in_inventory whose row vanished are no longer current —
  # keep everything, just out of scope.
  flagged <- cops_registry_query(con,
    "SELECT asset_id, rack, ru, hostname FROM (
       SELECT a.asset_id, a.rack, a.ru,
              COALESCE(NULLIF(a.canonical_hostname,''), a.inventory_name,
                       a.os_hostname) hostname
         FROM assets a WHERE a.in_inventory = 1)")
  for (i in seq_len(nrow(flagged))) {
    a <- flagged[i, , drop = FALSE]
    nm <- tolower(cops_registry_str(a$hostname) %||% "")
    inv <- tolower(cops_registry_str(
      cops_registry_get_asset(a$asset_id, con)$inventory_name) %||% "")
    if (nzchar(nm) && nm %in% present) next
    if (nzchar(inv) && inv %in% present) next
    cops_registry_upsert_asset(
      list(asset_id = a$asset_id, in_inventory = 0L), con)
    cur <- cops_registry_get_asset(a$asset_id, con)
    cops_asset_history_write(a$asset_id, "removed_from_inventory",
      state = .cops_asset_hist_state(cur), changed_by = actor,
      job_id = job_id, con = con)
  }
  invisible(length(present))
}

#' Build a history-state list from an asset row.
.cops_asset_hist_state <- function(a) {
  if (is.null(a)) return(list())
  list(
    hostname = cops_registry_str(
      a$canonical_hostname %||% a$inventory_name %||% a$os_hostname),
    rack = cops_registry_str(a$rack), ru = cops_registry_str(a$ru),
    height = cops_registry_str(a$height),
    profile = cops_registry_str(a$profile),
    bmc_ip = cops_registry_str(a$bmc_ip),
    lifecycle_state = cops_registry_str(a$lifecycle_state) %||% "active")
}

#' Apply one racks.csv row to the registry (commission or update).
cops_inventory_apply_row <- function(row, actor = "inventory", job_id = "",
                                     con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  host <- cops_registry_str(row$hostname)
  if (is.na(host) || !nzchar(host)) return(invisible(NULL))

  asset <- cops_registry_alias_lookup(host, con)
  asset_id <- asset$asset_id %||% NULL
  if (is.null(asset_id)) {
    hit <- cops_registry_find_asset("inventory_name", host, con)
    asset_id <- if (length(hit)) hit[[1]]$asset_id else NULL
  }
  # Recommission: a retired/removed asset row returning to racks.csv reuses
  # its durable asset_id — identity continuity, new lifecycle version.
  prev <- if (!is.null(asset_id))
    cops_registry_get_asset(asset_id, con) else NULL
  created <- is.null(asset_id)
  if (created) asset_id <- cops_asset_new_id(paste0("inventory:", host))

  fields <- list(asset_id = asset_id, inventory_name = host,
                 in_inventory = 1L)
  for (f in c("rack", "ru", "height", "profile", "bmc_ip")) {
    v <- cops_registry_str(row[[f]])
    if (!is.na(v)) fields[[f]] <- v
  }
  if (created) {
    fields$status <- "inventory_only"
    fields$lifecycle_state <- "active"
  } else if (!is.null(prev)) {
    if (identical(cops_registry_str(prev$status), "enrollment_pending") &&
        is.na(cops_registry_str(prev$agent_id)))
      fields$status <- "inventory_only"
    if (identical(cops_registry_str(prev$lifecycle_state), "retired"))
      fields$lifecycle_state <- "active"
  }
  cops_registry_upsert_asset(fields, con)

  # History: diff current vs previous placement and classify the change.
  now <- cops_registry_get_asset(asset_id, con)
  change <- NULL
  if (created) change <- "commissioned"
  else if (!is.null(prev)) {
    if (identical(cops_registry_str(prev$lifecycle_state), "retired"))
      change <- "recommissioned"
    else if (!identical(cops_registry_str(prev$rack),
                        cops_registry_str(now$rack)))
      change <- "rack_moved"
    else if (!identical(cops_registry_str(prev$ru),
                        cops_registry_str(now$ru)))
      change <- "ru_moved"
    else if (!identical(cops_registry_str(prev$profile),
                        cops_registry_str(now$profile)))
      change <- "profile_changed"
    else if (as.integer(prev$in_inventory %||% 0L) == 0L)
      change <- "recommissioned"
  }
  if (!is.null(change)) {
    cops_asset_history_write(asset_id, change,
      state = .cops_asset_hist_state(now), changed_by = actor,
      job_id = job_id, con = con)
  }

  # Every resolvable inventory column becomes an alias for this asset.
  for (f in intersect(c("hostname", "ssh_host", "slurm_name", "fqdn",
                        "os_hostname"), names(row))) {
    v <- cops_registry_str(row[[f]])
    if (!is.na(v) && nzchar(v)) {
      cops_registry_add_alias(asset_id, v, "inventory", "locked", con,
        kind = switch(f, hostname = "os_hostname", fqdn = "fqdn",
                      slurm_name = "slurm_nodename", "os_hostname"))
    }
  }
  invisible(asset_id)
}

#' Explicitly retire an asset — removes it from every active view while
#' preserving full history.
cops_asset_retire <- function(asset_id, actor = "", job_id = "",
                              con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  a <- cops_registry_get_asset(asset_id, con)
  if (is.null(a)) return(FALSE)
  cops_registry_upsert_asset(list(
    asset_id = asset_id, lifecycle_state = "retired",
    in_inventory = 0L, status = "retired"), con)
  cur <- cops_registry_get_asset(asset_id, con)
  cops_asset_history_write(asset_id, "retired",
    state = .cops_asset_hist_state(cur), changed_by = actor,
    job_id = job_id, con = con)
  TRUE
}

# ---------------------------------------------------------------------------
# Active scope — the single contract for "what exists right now"
# ---------------------------------------------------------------------------

#' Is an agent heartbeat recent enough to count as live?
cops_agent_live <- function(asset_row, stale_sec = NULL, offline_sec = NULL) {
  stale_sec <- stale_sec %||% 900L
  offline_sec <- offline_sec %||% 86400L
  seen <- suppressWarnings(as.POSIXct(
    cops_registry_str(asset_row$last_seen),
    format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  if (is.na(seen)) return(FALSE)
  difftime(Sys.time(), seen, units = "secs") <= offline_sec
}

#' The ONE current-scope contract.  Every consumer (alerts, fleet, counts,
#' dashboards, reports) uses this — no local re-filtering.
#'
#'   observable_now = in current racks.csv OR agent is live
#'   alertable      = observable_now AND lifecycle != retired
#'
#' `flags` also returns `unplaced` (live agent but not in inventory) so the
#' UI can show UNPLACED instead of an identity conflict.
cops_asset_scope <- function(asset_row, now = Sys.time()) {
  in_inv <- isTRUE(as.integer(asset_row$in_inventory %||% 0L) == 1L)
  live <- cops_agent_live(asset_row)
  retired <- identical(cops_registry_str(asset_row$lifecycle_state),
                       "retired") ||
             identical(cops_registry_str(asset_row$status), "retired")
  observable <- in_inv || live
  list(in_inventory = in_inv, agent_live = live, retired = retired,
       observable_now = observable, alertable = observable && !retired,
       unplaced = live && !in_inv)
}

#' Vectorized scope flags for a fleet frame — one pass, no per-row queries.
#' Adds columns: scope_observable, scope_alertable, scope_unplaced.
cops_assets_scope <- function(assets, now = Sys.time(),
                              offline_sec = 86400L) {
  if (is.null(assets) || !nrow(assets)) {
    for (c in c("scope_observable", "scope_alertable", "scope_unplaced",
                "scope_in_inventory", "scope_live"))
      assets[[c]] <- logical(0)
    return(assets)
  }
  inv <- !is.na(assets$in_inventory) &
         suppressWarnings(as.integer(assets$in_inventory)) == 1L
  seen <- suppressWarnings(as.POSIXct(
    ifelse(is.na(assets$last_seen), "", as.character(assets$last_seen)),
    format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  live <- !is.na(seen) &
          as.numeric(difftime(now, seen, units = "secs")) <= offline_sec
  strv <- function(x) ifelse(is.na(x), "", tolower(as.character(x)))
  retired <- strv(assets$lifecycle_state) == "retired" |
             strv(assets$status) == "retired"
  assets$scope_in_inventory <- inv
  assets$scope_live <- live
  assets$scope_observable <- inv | live
  assets$scope_unplaced <- live & !inv
  assets$scope_alertable <- assets$scope_observable & !retired
  assets
}

#' Asset rows currently in alertable scope (drops ghosts: not in racks.csv,
#' no live agent, or retired).
cops_assets_alertable <- function(assets = NULL, con = NULL) {
  assets <- assets %||% cops_registry_list_assets(con = con)
  cops_assets_scope(assets)[cops_assets_scope(assets)$scope_alertable, ,
                            drop = FALSE]
}

# ---------------------------------------------------------------------------
# BMC map migration — one-time move from name-keyed map to asset relationship
# ---------------------------------------------------------------------------

#' Resolve every bmc_map.txt entry to a stable asset and record the BMC
#' relationship directly on the asset (assets.bmc_ip + a `management`
#' alias).  Runtime resolution then needs no name transforms.  Idempotent:
#' safe to run repeatedly; bmc_map.txt is left in place until the migrated
#' relationships are proven.
cops_bmc_map_migrate <- function(bmc_map = NULL, actor = "bmc-migration",
                                 con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (is.null(bmc_map))
    bmc_map <- tryCatch(cops_bmc_map_entries(), error = function(e) NULL)
  if (is.null(bmc_map) || !length(bmc_map)) return(invisible(0L))
  migrated <- 0L
  for (nm in names(bmc_map)) {
    ip <- cops_registry_str(bmc_map[[nm]] %||% bmc_map[nm])
    if (is.na(ip) || !nzchar(ip)) next
    key <- sub("^drac-", "", nm, ignore.case = TRUE)
    res <- tryCatch(cops_resolve_asset(key, con = con),
                    error = function(e) NULL)
    asset_id <- res$asset_id %||% NULL
    if (is.null(asset_id)) next
    a <- cops_registry_get_asset(asset_id, con)
    cur <- cops_registry_str(a$bmc_ip)
    if (is.na(cur) || !nzchar(cur) || identical(cur, ip)) {
      if (!identical(cur, ip)) {
        cops_registry_upsert_asset(list(asset_id = asset_id, bmc_ip = ip), con)
        cops_asset_history_write(asset_id, "bmc_bound",
          state = .cops_asset_hist_state(cops_registry_get_asset(asset_id, con)),
          changed_by = actor, con = con)
      }
      cops_registry_add_alias(asset_id, ip, "bmc-map", "verified", con,
                            kind = "management")
      migrated <- migrated + 1L
    }
  }
  invisible(migrated)
}
