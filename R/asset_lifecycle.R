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
    .cops_asset_history_row(con, asset_id, change_type, state,
                           changed_by, job_id, now)
  })
  invisible(TRUE)
}

# Inner write — callers holding their own transaction (asset merge) use
# this directly; SQLite has no nested BEGIN support.
.cops_asset_history_row <- function(con, asset_id, change_type, state,
                                    changed_by, job_id, now) {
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
         FROM assets a WHERE a.in_inventory = 1 OR a.inventory_present = 1)")
  for (i in seq_len(nrow(flagged))) {
    a <- flagged[i, , drop = FALSE]
    nm <- tolower(cops_registry_str(a$hostname) %||% "")
    inv <- tolower(cops_registry_str(
      cops_registry_get_asset(a$asset_id, con)$inventory_name) %||% "")
    if (nzchar(nm) && nm %in% present) next
    if (nzchar(inv) && inv %in% present) next
    cops_registry_upsert_asset(
      list(asset_id = a$asset_id, in_inventory = 0L,
           inventory_present = 0L), con)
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
      a$inventory_name %||% a$canonical_hostname %||% a$os_hostname),
    rack = cops_registry_str(a$rack), ru = cops_registry_str(a$ru),
    height = cops_registry_str(a$height),
    profile = cops_registry_str(
      a$physical_profile %||% a$profile),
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
  # Recommission is NEVER implicit: a retired asset whose row reappears in
  # racks.csv stays retired — the row is an operator-visible inconsistency
  # (RETIRED / INVENTORY PRESENT), not an auto-reactivation.  Placement
  # fields are still tracked so the inconsistency stays accurate.
  prev <- if (!is.null(asset_id))
    cops_registry_get_asset(asset_id, con) else NULL
  retired <- !is.null(prev) &&
    identical(cops_registry_str(prev$lifecycle_state), "retired")
  created <- is.null(asset_id)
  if (created) asset_id <- cops_asset_new_id(paste0("inventory:", host))

  fields <- list(asset_id = asset_id, inventory_name = host,
                 in_inventory = 1L, inventory_present = 1L)
  for (f in c("rack", "ru", "height", "bmc_ip")) {
    v <- cops_registry_str(row[[f]])
    if (!is.na(v)) fields[[f]] <- v
  }
  # The file's `profile` is a PHYSICAL classification (server/switch/pdu…);
  # it lands on physical_profile so it can never collide with the agent's
  # runtime profile (compute/oob/…) stored in `profile`.
  pv <- cops_registry_str(row$profile)
  if (!is.na(pv)) fields$physical_profile <- pv
  if (created) {
    fields$status <- "inventory_only"
    fields$lifecycle_state <- "active"
  } else if (!is.null(prev)) {
    if (identical(cops_registry_str(prev$status), "enrollment_pending") &&
        is.na(cops_registry_str(prev$agent_id)))
      fields$status <- "inventory_only"
    # in_inventory stays 0 for retired assets — the flag means "current
    # production inventory" and a retired asset is never that.
    # inventory_present still records that the row physically exists so the
    # UI can surface RETIRED / INVENTORY PRESENT.
    if (retired) fields$in_inventory <- 0L
    # Upgraded pre-lifecycle databases have NULL lifecycle — adopt active
    # (never retired) so scope/history work without an explicit event.
    if (!is.null(prev) && is.na(cops_registry_str(prev$lifecycle_state)))
      fields$lifecycle_state <- "active"
  }
  cops_registry_upsert_asset(fields, con)

  # History: diff current vs previous placement and classify the change.
  now <- cops_registry_get_asset(asset_id, con)
  change <- NULL
  if (created) change <- "commissioned"
  else if (!is.null(prev) && !retired) {
    if (!identical(cops_registry_str(prev$rack),
                        cops_registry_str(now$rack)))
      change <- "rack_moved"
    else if (!identical(cops_registry_str(prev$ru),
                        cops_registry_str(now$ru)))
      change <- "ru_moved"
    else if (!identical(cops_registry_str(prev$physical_profile),
                        cops_registry_str(now$physical_profile)))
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

#' Explicit recommission — the ONLY path back from retired.  Journals a job
#' record and writes a lifecycle history event.  Returns the job id.
cops_asset_recommission <- function(asset_id, actor = "", con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  a <- cops_registry_get_asset(asset_id, con)
  if (is.null(a)) return(NULL)
  if (!identical(cops_registry_str(a$lifecycle_state), "retired"))
    return(NULL)
  job_id <- sprintf("recommission-%s-%d", asset_id, as.integer(Sys.time()))
  tryCatch(cops_job_journal_write(list(
    id = job_id, job_id = job_id, type = "asset", target = asset_id,
    command = "RECOMMISSION", actor = actor, requested_by = actor,
    status = "done", state = "done", progress = 1,
    idempotency_key = cops_job_idem_key("asset.recommission", asset_id),
    created_at = Sys.time(), started_at = Sys.time(),
    updated_at = Sys.time(), finished_at = Sys.time(),
    message = "asset recommissioned")), error = function(e)
      cops_swallow_log("recommission journal write", e))
  # If the row is still in runtime racks.csv (the RETIRED/INVENTORY
  # PRESENT inconsistency), recommission restores inventory membership.
  still_present <- isTRUE(as.integer(a$inventory_present %||% 0L) == 1L)
  cops_registry_upsert_asset(list(
    asset_id = asset_id, lifecycle_state = "active",
    in_inventory = if (still_present) 1L else 0L,
    status = if (is.na(cops_registry_str(a$agent_id)))
      "inventory_only" else "registered"), con)
  cur <- cops_registry_get_asset(asset_id, con)
  cops_asset_history_write(asset_id, "recommissioned",
    state = .cops_asset_hist_state(cur), changed_by = actor,
    job_id = job_id, con = con)
  job_id
}

# ---------------------------------------------------------------------------
# Active scope — the single contract for "what exists right now"
# ---------------------------------------------------------------------------

#' Is an agent heartbeat recent enough to count as live?
cops_agent_live <- function(asset_row, stale_sec = NULL, offline_sec = NULL) {
  if (is.null(stale_sec) || is.null(offline_sec)) {
    th <- if (exists("cops_agent_thresholds", mode = "function"))
      cops_agent_thresholds() else list(stale_sec = 900L, offline_sec = 7200L)
    stale_sec <- stale_sec %||% th$stale_sec
    offline_sec <- offline_sec %||% th$offline_sec
  }
  seen <- cops_registry_time(asset_row$last_seen)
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
       retired_in_inventory = retired &&
         isTRUE(as.integer(asset_row$inventory_present %||% 0L) == 1L),
       observable_now = observable, alertable = observable && !retired,
       unplaced = live && !in_inv)
}

#' Vectorized scope flags for a fleet frame — one pass, no per-row queries.
#' Adds columns: scope_observable, scope_alertable, scope_unplaced.
cops_assets_scope <- function(assets, now = Sys.time(),
                              offline_sec = NULL) {
  if (is.null(offline_sec)) {
    offline_sec <- if (exists("cops_agent_thresholds", mode = "function"))
      cops_agent_thresholds()$offline_sec else 7200L
  }
  if (is.null(assets) || !nrow(assets)) {
    for (c in c("scope_observable", "scope_alertable", "scope_unplaced",
                "scope_in_inventory", "scope_live"))
      assets[[c]] <- logical(0)
    return(assets)
  }
  inv <- !is.na(assets$in_inventory) &
         suppressWarnings(as.integer(assets$in_inventory)) == 1L
  seen <- suppressWarnings(tryCatch(as.POSIXct(
    ifelse(is.na(assets$last_seen), "", as.character(assets$last_seen)),
    tz = "UTC",
    tryFormats = c("%Y-%m-%dT%H:%M:%OSZ", "%Y-%m-%dT%H:%M:%SZ")),
    error = function(e) rep(as.POSIXct(NA), nrow(assets))))
  live <- !is.na(seen) &
          as.numeric(difftime(now, seen, units = "secs")) <= offline_sec
  strv <- function(x) ifelse(is.na(x), "", tolower(as.character(x)))
  parked <- strv(assets$lifecycle_state) %in% c("retired", "merged") |
            strv(assets$status) %in% c("retired", "merged")
  assets$scope_in_inventory <- inv
  assets$scope_live <- live
  assets$scope_observable <- inv | live
  assets$scope_unplaced <- live & !inv
  assets$scope_alertable <- assets$scope_observable & !parked
  assets
}

#' Asset rows currently in alertable scope (drops ghosts: not in racks.csv,
#' no live agent, or retired).
cops_assets_alertable <- function(assets = NULL, con = NULL) {
  assets <- assets %||% cops_registry_list_assets(con = con)
  cops_assets_scope(assets)[cops_assets_scope(assets)$scope_alertable, ,
                            drop = FALSE]
}

#' Snapshot-node names the asset registry has removed from alert scope.
#' The rule engine uses this ONE contract instead of re-filtering: a name is
#' excluded only when every registry asset claiming it is non-alertable
#' (retired/merged) — if any alertable asset also carries the name, the live
#' asset wins and the node keeps evaluating.  Fail-open: a registry error
#' returns an empty set so alerting is never silently disabled by an outage.
cops_alert_excluded_names <- function(con = NULL) {
  tryCatch({
    own <- is.null(con)
    if (own) {
      con <- cops_registry_db()
      cops_registry_init(con)
    }
    on.exit(if (own) cops_registry_close(con))
    assets <- cops_registry_list_assets(con = con)
    if (is.null(assets) || !nrow(assets)) return(character(0))
    assets <- cops_assets_scope(assets)
    strv <- function(x) ifelse(is.na(x), "", tolower(as.character(x)))
    parked <- strv(assets$lifecycle_state) %in% c("retired", "merged") |
              strv(assets$status) %in% c("retired", "merged")
    name_fields <- c("inventory_name", "os_hostname", "slurm_name",
                     "canonical_hostname", "fqdn", "agent_id")
    names_of <- function(rows) {
      if (!nrow(rows)) return(character(0))
      vals <- unlist(lapply(name_fields, function(f)
        if (f %in% names(rows)) as.character(rows[[f]]) else character(0)),
        use.names = FALSE)
      unique(tolower(vals[!is.na(vals) & nzchar(vals)]))
    }
    # Only parked (retired/merged) assets suppress — unobservable ghosts do
    # not, so a stale registry flag can never silence live telemetry.
    setdiff(names_of(assets[parked, , drop = FALSE]),
            names_of(assets[assets$scope_alertable, , drop = FALSE]))
  }, error = function(e) character(0))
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

# ---------------------------------------------------------------------------
# Asset merge — strong evidence proved two registry rows are one machine
# ---------------------------------------------------------------------------

#' Merge `duplicate_id` into `primary_id`.  The primary keeps its durable
#' asset_id and inventory binding; the duplicate's agent linkage, hardware
#' facts, aliases and update jobs move over, then it is parked as
#' status="merged" (never deleted — history must stay reconstructable).
cops_asset_merge <- function(primary_id, duplicate_id, evidence = "",
                             actor = "correlation", con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (is.null(primary_id) || is.null(duplicate_id) ||
      identical(primary_id, duplicate_id)) return(invisible(FALSE))
  pri <- cops_registry_get_asset(primary_id, con)
  dup <- cops_registry_get_asset(duplicate_id, con)
  if (is.null(pri) || is.null(dup)) return(invisible(FALSE))
  # Contradictory operator-assigned BMC IPs prove two physical boxes —
  # refuse the merge no matter how strong the software evidence looks
  # (cloned images share machine_id_hash across distinct nodes).
  pbmc <- cops_bmc_ip_normalize(cops_registry_str(pri$bmc_ip))
  dbmc <- cops_bmc_ip_normalize(cops_registry_str(dup$bmc_ip))
  if (!is.na(pbmc) && !is.na(dbmc) && !identical(pbmc, dbmc)) {
    return(invisible(FALSE))
  }

  # A merge is all-or-nothing: field carry-over, alias/job moves, parking
  # and history either all commit or all roll back — a half-merged pair
  # would corrupt identity permanently.
  DBI::dbWithTransaction(con, {
    # Carry over fields the primary lacks (agent/hardware/runtime facts).
    carry <- c("agent_id", "os_hostname", "canonical_hostname", "fqdn",
               "machine_id_hash", "product_uuid", "serial", "agent_version",
               "api_version", "schema_version", "installed_version",
               "certificate_fingerprint", "certificate_serial",
               "certificate_expiry", "last_seen", "agent_uptime_s",
               "routes_json", "capabilities_json", "health_json",
               "virt_json", "slurm_name", "slurm_hostname", "slurm_addr",
               "cluster", "ssh_host", "ssh_port", "desired_version",
               "update_channel", "update_policy", "last_update_job",
               "last_update_result")
    fields <- list(asset_id = primary_id)
    for (f in carry) {
      pv <- cops_registry_str(pri[[f]]); dv <- cops_registry_str(dup[[f]])
      if ((is.na(pv) || !nzchar(pv)) && !is.na(dv) && nzchar(dv))
        fields[[f]] <- dv
    }
    if (cops_registry_str(pri$status) %in%
        c("inventory_only", "slurm_only", "enrollment_pending")) {
      ds <- cops_registry_str(dup$status)
      if (!is.na(ds) && ds %in% c("registered", "healthy",
                                  "enrollment_pending"))
        fields$status <- ds
    }
    cops_registry_upsert_asset(fields, con)

    # Move the duplicate's aliases + update jobs to the primary.
    cops_registry_exec(con,
      "UPDATE aliases SET asset_id = ? WHERE asset_id = ?",
      list(primary_id, duplicate_id))
    tryCatch(cops_registry_exec(con,
      "UPDATE update_jobs SET asset_id = ? WHERE asset_id = ?",
      list(primary_id, duplicate_id)), error = function(e) NULL)

    # Park the duplicate: unlinked, unalertable, still queryable.
    cops_registry_upsert_asset(list(
      asset_id = duplicate_id, status = "merged", lifecycle_state = "merged",
      in_inventory = 0L, inventory_present = 0L, agent_id = NULL), con)
    # agent_id NULL would skip the column — clear it explicitly.
    cops_registry_exec(con,
      "UPDATE assets SET agent_id = NULL, last_seen = NULL,
         machine_id_hash = NULL, product_uuid = NULL, serial = NULL
       WHERE asset_id = ?",
      list(duplicate_id))

    note <- sprintf("merged into %s (%s)", primary_id, evidence)
    hnow <- cops_registry_now()
    .cops_asset_history_row(con, duplicate_id, "merged",
      state = .cops_asset_hist_state(dup), changed_by = actor,
      job_id = "", now = hnow)
    .cops_asset_history_row(con, primary_id, "absorbed_duplicate",
      state = .cops_asset_hist_state(cops_registry_get_asset(primary_id, con)),
      changed_by = paste(actor, note), job_id = "", now = hnow)
  })
  invisible(TRUE)
}
