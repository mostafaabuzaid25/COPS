# R/inventory_live_sync.R — registry-authoritative inventory mutation.
#
# MODEL (schema v15): the agent registry database is the authoritative
# store for rack placement and lifecycle — rack_placements holds one row
# per placed asset, assets carry lifecycle_state
# (discovered/commissioned/decommissioned) and the bmc_user/bmc_check
# operator fields, and racks holds registered empty racks.  racks.csv is
# a CONTROLLED EXPORT (5 columns: hostname,KH,RU,H,bmc_ip) — reads that
# still need the file get the export; placement truth never lives there.
#
#   live agent facts ──> assets (heartbeat/enroll) ──> projection
#   operator writes  ──> cops_inventory_mutate() ──> DB txn -> project
#                                                    -> CSV export
#
# Live sync no longer writes the CSV or appends rows: live identity is
# already stored on assets by the heartbeat path, so a sync pass is
# simply refresh-the-projection + conditional re-export.  The BMC
# collision diagnostic (multi-claimant normalized BMC key) is preserved.
#
# Sync is LOCAL: registry + file only — no network calls, no fleet job.
# Writes are coalesced (dirty mark + interval), content-compared (no
# mtime churn when equivalent), single-backup (.prev) and atomic
# (temp+rename).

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
#' they reported a usable in-band BMC address.
#'
#' COLLISION = FAIL SAFE: when two or more live agents claim the same
#' normalized BMC IP, NO live mutation happens for that key — the claim
#' is ambiguous and the canonical CSV row stands as authored.  The
#' collision is recorded as a structured integrity diagnostic (audit +
#' counter); it is never an identity-conflict state and never picks a
#' "freshest" winner.
#'
#' Returns list(map = <name-keyed env of agent row lists>,
#'             collisions = data.frame(bmc_ip, claimants),
#'             collided_keys = integer).
cops_inventory_live_by_bmc <- function(assets = NULL) {
  if (is.null(assets)) {
    assets <- tryCatch({
      con <- cops_registry_db(); cops_registry_init(con)
      on.exit(cops_registry_close(con))
      cops_registry_list_assets(con = con)
    }, error = function(e) NULL)
  }
  # Pass 1: group claimants per normalized BMC key; agents with no BMC
  # identity claim their canonical hostname instead (same fail-safe:
  # multi-claimant names never bind).
  claims <- new.env(parent = emptyenv())
  hn_claims <- new.env(parent = emptyenv())
  if (!is.null(assets) && nrow(assets)) {
    for (i in seq_len(nrow(assets))) {
      a <- as.list(assets[i, , drop = FALSE])
      if (!cops_inventory_agent_live(a)) next
      nbmc <- cops_bmc_ip_normalize(a$agent_bmc_ip)
      if (is.na(nbmc)) {
        hn <- cops_registry_str(a$os_hostname)
        if (is.na(hn) || !nzchar(hn))
          hn <- cops_registry_str(a$inventory_name)
        if (is.na(hn) || !nzchar(hn)) next
        key <- tolower(trimws(hn))
        hn_claims[[key]] <- c(hn_claims[[key]], list(a))
        next
      }
      claims[[nbmc]] <- c(claims[[nbmc]], list(a))
    }
  }
  # Pass 2: single claimants map; multi-claimants are skipped + diagnosed.
  live_by <- new.env(parent = emptyenv())
  collisions <- list()
  for (nbmc in ls(claims)) {
    group <- claims[[nbmc]]
    if (length(group) > 1L) {
      collisions[[length(collisions) + 1L]] <- list(
        bmc_ip = nbmc,
        claimants = paste(vapply(group, function(a)
          cops_registry_str(a$asset_id), character(1)), collapse = "|"))
      next
    }
    live_by[[nbmc]] <- group[[1L]]
  }
  # Pass 3: single-claimant hostname map for BMC-less live agents.
  live_hn <- new.env(parent = emptyenv())
  hn_collisions <- character(0)
  for (key in ls(hn_claims)) {
    group <- hn_claims[[key]]
    if (length(group) > 1L) {
      hn_collisions <- c(hn_collisions, key)
      next
    }
    live_hn[[key]] <- group[[1L]]
  }
  list(map = live_by, no_bmc = live_hn,
       hostname_collisions = hn_collisions,
       collided_keys = length(collisions),
       collisions = if (length(collisions))
         do.call(rbind, lapply(collisions, as.data.frame,
                               stringsAsFactors = FALSE))
       else NULL)
}

#' Read an inventory CSV as a raw canonical frame (canonical file-column
#' names, all character, no derivation).  Both headers are understood:
#' the current 5-column contract (hostname,KH,RU,H,bmc_ip — KH/RU/H map
#' to rack/ru/height) and the legacy 8-column file
#' (hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check).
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
  # 5-column contract aliases.
  if ("KH" %in% names(frame) && !"rack" %in% names(frame))
    frame$rack <- frame$KH
  if ("RU" %in% names(frame) && !"ru" %in% names(frame))
    frame$ru <- frame$RU
  if ("H" %in% names(frame) && !"height" %in% names(frame))
    frame$height <- frame$H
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

#' Serialize all racks.csv mutations through a mkdir lock — one writer at
#' a time across operator saves and the heartbeat sync.  Returns the lock
#' path (release with cops_inventory_unlock) or NULL on timeout.
#' The holder records its pid inside the lock dir; a contending caller
#' breaks the lock when the holder is dead or the dir outlives stale_s —
#' a crashed writer must never wedge inventory writes forever.
cops_inventory_lock <- function(path, timeout_s = 10, stale_s = 300) {
  lock <- paste0(path, ".update.lock")
  deadline <- Sys.time() + timeout_s
  repeat {
    if (dir.create(lock, showWarnings = FALSE)) {
      tryCatch(writeLines(as.character(Sys.getpid()),
                          file.path(lock, "pid")),
               error = function(e) NULL)
      return(lock)
    }
    if (cops_inventory_lock_stale(lock, stale_s)) {
      tryCatch(unlink(lock, recursive = TRUE), error = function(e) NULL)
      next
    }
    if (Sys.time() >= deadline) return(NULL)
    Sys.sleep(0.05)
  }
}

cops_inventory_lock_stale <- function(lock, stale_s = 300) {
  info <- file.info(lock)
  if (is.na(info$mtime)) return(FALSE)
  pid_file <- file.path(lock, "pid")
  if (file.exists(pid_file)) {
    pid <- suppressWarnings(
      as.integer(readLines(pid_file, warn = FALSE)[1L]))
    if (!is.na(pid) && pid > 0L)
      return(pid != Sys.getpid() &&
             !dir.exists(file.path("/proc", pid)))
  }
  as.numeric(difftime(Sys.time(), info$mtime, units = "secs")) > stale_s
}

cops_inventory_unlock <- function(lock) {
  if (!is.null(lock) && nzchar(lock))
    tryCatch(unlink(lock, recursive = TRUE), error = function(e) NULL)
  invisible(TRUE)
}

#' Frame-level live overlay — DIAGNOSTICS ONLY under the v15 model.
#' Live identity (hostname/profile/bmc_ip) is written to assets by the
#' heartbeat/enroll path itself; nothing here mutates the frame or the
#' CSV.  The frame passes through unchanged and the report carries the
#' collision diagnostics (multi-claimant BMC keys / hostnames are a
#' fail-safe integrity signal, never an auto-merge).  Kept for call-site
#' and report-field compatibility.
#' Returns list(frame, report).
cops_inventory_live_apply <- function(frame, assets = NULL) {
  live <- cops_inventory_live_by_bmc(assets)
  live_by <- live$map
  live_hn <- live$no_bmc
  report <- list(
    live_agents = length(ls(live_by)),
    no_bmc_agents = length(ls(live_hn)),
    matched = 0L, hostname_updated = 0L, profile_updated = 0L,
    bmc_normalized = 0L, appended = 0L, appended_no_bmc = 0L,
    offline_preserved = 0L,
    collisions = live$collisions,
    collided_keys = live$collided_keys,
    hostname_collisions = live$hostname_collisions,
    appended_hosts = character(0),
    changed_rows = character(0))
  if (nrow(frame)) {
    for (i in seq_len(nrow(frame))) {
      nbmc <- cops_bmc_ip_normalize(frame$bmc_ip[i])
      if (is.na(nbmc) || is.null(live_by[[nbmc]]))
        report$offline_preserved <- report$offline_preserved + 1L
      else
        report$matched <- report$matched + 1L
    }
  }
  list(frame = frame, report = report)
}

#' Structured sync audit — silent in the UI, traceable in history.
cops_inventory_live_audit <- function(report) {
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
  if (!is.null(report$collisions))
    tryCatch(cops_audit_log("inventory_live_bmc_collision",
             target = paste(report$collisions$bmc_ip, collapse = ","),
             result = "integrity", actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  invisible(TRUE)
}

#' Set of normalized BMC keys currently claimed by live agents — used by
#' edit surfaces to mark live-bound rows read-only.  Collided keys are
#' excluded (fail-safe: no live mapping).
cops_inventory_live_keys <- function() {
  live <- tryCatch(cops_inventory_live_by_bmc(), error = function(e) NULL)
  if (is.null(live)) character(0) else ls(live$map)
}

#' Canonical hostnames claimed by live BMC-less agents — the binding key
#' for no-BMC inventory records.  Collided names are excluded (fail-safe).
cops_inventory_live_hosts <- function() {
  live <- tryCatch(cops_inventory_live_by_bmc(), error = function(e) NULL)
  if (is.null(live)) character(0) else ls(live$no_bmc)
}

#' THE inventory sync — v15 semantics.  Live agents never write the CSV:
#' identity facts already landed on `assets` via the heartbeat path, so a
#' sync pass is (a) refresh the inventory_rows projection from the DB,
#' (b) re-export racks.csv ONLY when the exported text changed,
#' (c) audit any live BMC-key collisions.  No appends anywhere: an
#' unplaced asset is simply an asset without a rack_placements row.
#'
#' dry_run = TRUE computes the export diff without touching the file.
cops_inventory_live_sync <- function(path = NULL, dry_run = FALSE,
                                     assets = NULL) {
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  if (!nzchar(path)) return(NULL)
  if (!dry_run && exists("cops_fixture_guard", mode = "function"))
    cops_fixture_guard(extra_paths = path)
  lock <- if (dry_run) NULL
    else cops_inventory_lock(path, timeout_s = 2)
  if (is.null(lock) && !dry_run) return(NULL)   # writer busy — keep dirty
  on.exit(if (!is.null(lock)) cops_inventory_unlock(lock))
  con <- tryCatch({ c <- cops_registry_db(); cops_registry_init(c); c },
                  error = function(e) NULL)
  if (is.null(con)) return(NULL)
  on.exit(cops_registry_close(con), add = TRUE)

  # Live diagnostics — multi-claimant keys audited, never merged.
  live <- cops_inventory_live_by_bmc(assets)
  applied <- cops_inventory_live_apply(data.frame(), assets = assets)

  tryCatch(cops_inventory_rows_refresh(con = con),
           error = function(e) NULL)

  report <- c(list(path = path, dry_run = isTRUE(dry_run),
                   changed = FALSE, csv_exported = FALSE),
              applied$report)
  new_text <- cops_racks_csv_text(con)
  if (is.null(new_text)) {
    report$error <- "export render failed"
    return(report)
  }
  before <- tryCatch(paste(readLines(path, warn = FALSE), collapse = "\n"),
                     error = function(e) "")
  report$changed <- !identical(before, new_text)
  if (dry_run || !report$changed) {
    cops_inventory_live_audit(report)
    return(report)
  }
  # Never let an automatic pass export an empty placement set over a
  # populated file: zero rack_placements + a file that still carries
  # placed rows means the v15 data migration has not populated the DB
  # yet — not an operator clear (explicit clears go through
  # cops_inventory_mutate, which exports unconditionally).
  n_pl <- tryCatch(as.integer(DBI::dbGetQuery(con,
    "SELECT COUNT(*) n FROM rack_placements")$n[1]),
    error = function(e) 0L)
  if (n_pl == 0L) {
    file_placed <- tryCatch({
      d <- utils::read.csv(path, stringsAsFactors = FALSE,
                           colClasses = "character", check.names = FALSE)
      rk <- if ("rack" %in% names(d)) d$rack else d$KH
      hn <- d$hostname
      sum(nzchar(trimws(rk)) & nzchar(trimws(hn)), na.rm = TRUE)
    }, error = function(e) 0L)
    if (file_placed > 0L) {
      report$csv_exported <- FALSE
      report$error <- paste("export deferred — rack_placements is empty",
        "while the file still places devices (pre-migration state)")
      tryCatch(cops_audit_log("inventory_csv_export",
               target = basename(path), result = "warn",
               detail = list(reason = report$error),
               actor = "inventory-sync", email = FALSE),
               error = function(e) NULL)
      return(report)
    }
  }
  exp <- cops_racks_csv_export(con, path)
  report$csv_exported <- isTRUE(exp$ok)
  if (!isTRUE(exp$ok)) {
    report$error <- exp$error
    tryCatch(cops_audit_log("inventory_csv_export",
             target = basename(path), result = "error",
             detail = list(error = cops_or_dash(exp$error, "")),
             actor = "inventory-sync", email = FALSE),
             error = function(e) NULL)
  }
  cops_inventory_live_audit(report)
  report
}

#' Bind one inventory-frame row to a registry asset.
#' Precedence: normalized bmc_ip against agent_bmc_ip OR the operator
#' bmc_ip field, then a unique case-insensitive hostname match across
#' canonical/os/inventory names and active aliases.  Returns
#' list(asset_id, ambiguous, reason).
.cops_inventory_bind_asset <- function(con, hostname, bmc_ip,
                                       assets = NULL) {
  if (is.null(assets))
    assets <- cops_registry_query(con,
      "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
              agent_bmc_ip, bmc_ip FROM assets")
  hn <- tolower(trimws(cops_or_dash(hostname, "")))
  nb <- cops_bmc_ip_normalize(cops_or_dash(bmc_ip, ""))
  if (!is.na(nb)) {
    hit <- which(vapply(seq_len(nrow(assets)), function(i) {
      a1 <- cops_bmc_ip_normalize(assets$agent_bmc_ip[i])
      a2 <- cops_bmc_ip_normalize(assets$bmc_ip[i])
      (!is.na(a1) && a1 == nb) || (!is.na(a2) && a2 == nb)
    }, logical(1)))
    if (length(hit) == 1L)
      return(list(asset_id = assets$asset_id[hit], bound_by = "bmc_ip"))
    if (length(hit) > 1L) {
      # Multi-claimant BMC key: an exact hostname match narrows the claim
      # deterministically (operator rows name the device); without one
      # the row stays ambiguous — never a silent winner.
      hn <- tolower(trimws(cops_or_dash(hostname, "")))
      if (nzchar(hn)) {
        eq <- function(v) {
          lv <- tolower(trimws(as.character(v)))
          lv[is.na(lv)] <- ""
          lv == hn
        }
        narrow <- hit[eq(assets$canonical_hostname[hit]) |
                      eq(assets$os_hostname[hit]) |
                      eq(assets$inventory_name[hit])]
        if (length(narrow) == 1L)
          return(list(asset_id = assets$asset_id[narrow],
                      bound_by = "bmc_ip+hostname"))
      }
      return(list(asset_id = NULL, ambiguous = TRUE,
                  reason = sprintf("bmc_ip %s claims %d assets",
                                   nb, length(hit))))
    }
  }
  if (nzchar(hn)) {
    eq <- function(v) {
      lv <- tolower(trimws(as.character(v)))
      lv[is.na(lv)] <- ""
      nzchar(lv) & lv == hn
    }
    hit <- which(eq(assets$canonical_hostname) | eq(assets$os_hostname) |
                 eq(assets$inventory_name))
    al <- tryCatch(cops_registry_query(con,
      "SELECT asset_id, alias FROM aliases WHERE active = 1"),
      error = function(e) NULL)
    if (!is.null(al) && nrow(al)) {
      alv <- tolower(trimws(as.character(al$alias)))
      ah <- which(!is.na(alv) & alv == hn)
      if (length(ah)) hit <- unique(c(hit,
        match(al$asset_id[ah], assets$asset_id)))
    }
    hit <- hit[!is.na(hit)]
    if (length(hit) == 1L)
      return(list(asset_id = assets$asset_id[hit], bound_by = "hostname"))
    if (length(hit) > 1L)
      return(list(asset_id = NULL, ambiguous = TRUE,
                  reason = sprintf("hostname '%s' matches %d assets",
                                   hostname, length(hit))))
  }
  list(asset_id = NULL, ambiguous = FALSE, reason = "no asset matches")
}

#' THE one inventory mutation path — every operator write funnels here:
#' lock -> read the DB-authoritative frame -> apply mutation -> diff
#' against the registry and apply inside ONE transaction (placement
#' upsert/delete per asset, operator field writes, lifecycle transitions,
#' rack placeholder registry) -> inventory_rows refresh -> racks.csv
#' export (atomic; failure is reported, never silent) -> audit.
#'
#' `mutate` receives the canonical 8-column frame (hostname, rack, ru,
#' height, profile, bmc_ip, bmc_user, bmc_check) built from the registry
#' and returns the replacement frame.  Contract:
#'   - a changed hostname on a `server` asset is REJECTED (agent-owned)
#'   - a changed hostname on an `infra` asset renames it
#'   - profile/bmc_ip/bmc_user/bmc_check write through to the asset
#'   - a row gaining rack+ru creates/updates the placement and sets
#'     lifecycle commissioned; losing rack+ru deletes the placement and
#'     sets lifecycle discovered
#'   - a row for an unknown asset errors `unmatched` unless
#'     create_infra=TRUE (import paths), which creates an `infra` asset
#'   - removing a live-agent row unplaces it (discovered); removing an
#'     infra or agent-less row decommissions it
#'   - blank-hostname rows with a rack are registered empty racks
#' Returns list(ok, csv_exported, error, report...).
cops_inventory_mutate <- function(path, mutate, actor = "operator",
                                  op = "inventory_mutation",
                                  create_infra = FALSE) {
  if (!nzchar(path %||% "")) return(list(ok = FALSE, error = "no path"))
  # Fixture/dev instances may never write into production territory
  # (no-op for production services — they never set COPS_DEV_INSTANCE).
  if (exists("cops_fixture_guard", mode = "function"))
    cops_fixture_guard(extra_paths = path)
  lock <- cops_inventory_lock(path, timeout_s = 10)
  if (is.null(lock))
    return(list(ok = FALSE, error = "inventory busy"))
  on.exit(cops_inventory_unlock(lock))

  con <- tryCatch({ c <- cops_registry_db(); cops_registry_init(c); c },
                  error = function(e) NULL)
  if (is.null(con))
    return(list(ok = FALSE, error = "registry unavailable"))
  on.exit(cops_registry_close(con), add = TRUE)

  frame0 <- cops_inventory_frame_db(con)
  pub <- frame0[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  before_rev <- tryCatch(cops_registry_sha256(
    cops_inventory_csv_text(pub)), error = function(e) "")

  mutated <- tryCatch(mutate(pub), error = function(e) e)
  if (inherits(mutated, "error"))
    return(list(ok = FALSE, error = conditionMessage(mutated)))
  if (is.null(mutated) || !is.data.frame(mutated))
    return(list(ok = FALSE, error = "mutation returned no frame"))
  for (col in COPS_INVENTORY_FILE_COLUMNS)
    if (!col %in% names(mutated)) mutated[[col]] <- ""
  mutated <- mutated[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  mutated[is.na(mutated)] <- ""
  for (col in COPS_INVENTORY_FILE_COLUMNS)
    mutated[[col]] <- as.character(mutated[[col]])

  # Structural validation of the staged frame (legacy 8-column shape —
  # the validator speaks canonical columns, not the 5-col export).
  report <- c(list(path = path, op = op, actor = actor,
                   rows = nrow(mutated), changed = FALSE,
                   revision_before = before_rev),
              cops_inventory_live_apply(mutated)$report)
  if (exists("cops_inventory_validate", mode = "function")) {
    stage <- tempfile(pattern = ".racks-validate.", tmpdir = dirname(path))
    on.exit(unlink(stage), add = TRUE)
    write.csv(mutated[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE], stage,
              row.names = FALSE, quote = FALSE, na = "")
    v_new <- tryCatch(cops_inventory_validate(stage), error = function(e) NULL)
    v_old <- tryCatch(cops_inventory_validate(path),  error = function(e) NULL)
    if (is.null(v_new))
      return(list(ok = FALSE, error = "staged frame failed to parse"))
    e_new <- as.integer(cops_or_dash(v_new$summary$errors, 0L))
    e_old <- as.integer(cops_or_dash(v_old$summary$errors, 0L))
    report$validation <- list(errors = e_new, preexisting = e_old)
    if (e_new > e_old)
      tryCatch(cops_audit_log("inventory_validation_delta",
               target = sprintf("%s: +%d error(s)", basename(path),
                                e_new - e_old),
               result = "warn", actor = actor, email = FALSE),
               error = function(e) NULL)
  }

  assets <- cops_registry_query(con,
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
            agent_bmc_ip, bmc_ip, bmc_user, bmc_check, profile, cluster,
            asset_kind, lifecycle_state, agent_id
     FROM assets")
  now <- cops_registry_now()
  errors <- character(0)
  unmatched <- character(0)
  changes <- list(placed = 0L, unplaced = 0L, updated = 0L,
                  created = 0L, removed = 0L, racks = 0L)
  bound_ids <- character(0)

  txn <- tryCatch({
    DBI::dbWithTransaction(con, {
      for (i in seq_len(nrow(mutated))) {
        row <- as.list(mutated[i, , drop = FALSE])
        hn <- trimws(row$hostname)
        rack <- trimws(row$rack)
        ru <- trimws(row$ru)

        # Rack placeholder: blank hostname + rack -> registered rack.
        if (!nzchar(hn) && nzchar(rack)) {
          hh <- suppressWarnings(as.integer(ru))
          if (is.na(hh)) hh <- suppressWarnings(as.integer(row$height))
          cops_registry_exec(con,
            "INSERT OR REPLACE INTO racks
               (rack, height, created_at, updated_at)
             VALUES (?, ?, COALESCE((SELECT created_at FROM racks
                    WHERE rack = ?), ?), ?)",
            list(rack, if (is.na(hh)) NA_integer_ else hh, rack, now, now))
          changes$racks <- changes$racks + 1L
          next
        }
        if (!nzchar(hn)) next   # blank row — nothing to bind or keep

        bind <- .cops_inventory_bind_asset(con, hn, row$bmc_ip, assets)
        aid <- bind$asset_id
        if (is.null(aid) && isTRUE(bind$ambiguous)) {
          errors <- c(errors, sprintf("%s: %s", hn, bind$reason))
          next
        }
        if (is.null(aid)) {
          if (!create_infra) {
            unmatched <- c(unmatched, hn); next
          }
          # Import path only — agent-less infra asset (never a guess at a
          # live agent: live assets are created by heartbeat/enroll).
          aid <- cops_asset_new_id(seed = paste0("infra:", tolower(hn)))
          if (aid %in% assets$asset_id) aid <- cops_asset_new_id()
          nb <- cops_bmc_ip_normalize(row$bmc_ip)
          cops_registry_upsert_asset(list(
            asset_id = aid, inventory_name = hn, canonical_hostname = hn,
            profile = if (exists("cops_profile_normalize"))
              cops_profile_normalize(row$profile) else row$profile,
            bmc_ip = if (is.na(nb)) row$bmc_ip else nb,
            bmc_user = row$bmc_user, bmc_check = row$bmc_check,
            asset_kind = "infra", lifecycle_state = "discovered",
            status = "inventory_only"), con = con)
          assets <- rbind(assets, data.frame(
            asset_id = aid, canonical_hostname = hn, os_hostname = "",
            inventory_name = hn, agent_bmc_ip = "",
            bmc_ip = row$bmc_ip, bmc_user = row$bmc_user,
            bmc_check = row$bmc_check, profile = row$profile,
            cluster = "", asset_kind = "infra",
            lifecycle_state = "discovered", agent_id = "",
            stringsAsFactors = FALSE))
          changes$created <- changes$created + 1L
        }
        if (aid %in% bound_ids) {
          errors <- c(errors,
            sprintf("%s: duplicate row binds asset %s", hn, aid))
          next
        }
        bound_ids <- c(bound_ids, aid)
        a <- assets[assets$asset_id == aid, , drop = FALSE]
        kind <- tolower(cops_or_dash(a$asset_kind[1], "server"))
        cur_hn <- cops_or_dash(a$canonical_hostname[1], "")
        if (!nzchar(cur_hn)) cur_hn <- cops_or_dash(a$os_hostname[1], "")
        if (!nzchar(cur_hn)) cur_hn <- cops_or_dash(a$inventory_name[1], "")

        if (!identical(tolower(hn), tolower(cur_hn))) {
          if (identical(kind, "server")) {
            errors <- c(errors, sprintf(
              "%s: hostname is agent-owned for server assets (asset %s)",
              hn, aid))
            next
          }
          cops_registry_upsert_asset(list(asset_id = aid,
            canonical_hostname = hn, inventory_name = hn), con = con)
          if (exists(".cops_asset_history_row", mode = "function"))
            tryCatch(.cops_asset_history_row(con, aid, "hostname_changed",
              list(hostname = hn, lifecycle_state =
                     cops_or_dash(a$lifecycle_state[1], "")),
              actor, "", now), error = function(e) NULL)
        }

        # Operator-editable fields -> asset.
        upd <- list(asset_id = aid)
        row_prof <- trimws(row$profile)
        cur_prof <- cops_or_dash(a$profile[1], "")
        if (nzchar(row_prof)) {
          np <- if (exists("cops_profile_normalize"))
            cops_profile_normalize(row_prof) else row_prof
          if (!identical(np, cur_prof)) upd$profile <- np
        }
        nb <- cops_bmc_ip_normalize(row$bmc_ip)
        ag_bmc <- cops_bmc_ip_normalize(a$agent_bmc_ip[1])
        op_bmc <- cops_bmc_ip_normalize(a$bmc_ip[1])
        if (!is.na(nb)) {
          if (!is.na(ag_bmc) && !identical(nb, ag_bmc)) {
            errors <- c(errors, sprintf(
              "%s: bmc_ip %s conflicts with agent-reported %s",
              hn, nb, ag_bmc))
            next
          }
          if (is.na(ag_bmc) && (is.na(op_bmc) || !identical(nb, op_bmc)))
            upd$bmc_ip <- nb
        } else if (!is.na(op_bmc) && is.na(ag_bmc)) {
          upd$bmc_ip <- ""   # operator cleared the BMC cell
        }
        for (f in c("bmc_user", "bmc_check")) {
          if (!identical(trimws(row[[f]]),
                         cops_or_dash(a[[f]][1], "")))
            upd[[f]] <- trimws(row[[f]])
        }
        if (length(upd) > 1L) {
          cops_registry_upsert_asset(upd, con = con)
          changes$updated <- changes$updated + 1L
        }

        # Placement.
        placed_now <- nrow(cops_registry_query(con,
          "SELECT 1 FROM rack_placements WHERE asset_id = ?",
          list(aid))) > 0L
        if (nzchar(rack) && nzchar(ru)) {
          cur_lc <- tolower(cops_or_dash(a$lifecycle_state[1], ""))
          if (cur_lc %in% COPS_ASSET_LIFECYCLE_PARKED) {
            errors <- c(errors, sprintf(
              "%s: asset %s is %s — recommission before placing",
              hn, aid, cur_lc))
            next
          }
          ru_i <- suppressWarnings(as.integer(ru))
          h_i <- suppressWarnings(as.integer(row$height))
          if (is.na(ru_i)) {
            errors <- c(errors, sprintf(
              "%s: non-integer ru '%s' (bay-shaped placements are not supported)",
              hn, ru))
            next
          }
          if (is.na(h_i) || h_i < 1L) h_i <- 1L
          ps <- .cops_placement_set_tx(con, aid, rack, ru_i, h_i,
                                       actor, op, now)
          if (!isTRUE(ps$ok)) {
            errors <- c(errors, sprintf(
              "%s: RU span %s U%d-%d overlaps %s", hn, rack,
              ru_i - h_i + 1L, ru_i, paste(ps$conflict, collapse = ",")))
            next
          }
          changes$placed <- changes$placed + 1L
          if (exists(".cops_asset_history_row", mode = "function"))
            tryCatch(.cops_asset_history_row(con, aid,
              if (placed_now) "rack_moved" else "commissioned",
              list(hostname = hn, rack = rack, ru = ru, height = row$height,
                   lifecycle_state = "commissioned"),
              actor, "", now), error = function(e) NULL)
          .cops_lifecycle_set_tx(con, aid, "commissioned", actor,
                                 op, now)
        } else if (placed_now) {
          cops_registry_exec(con,
            "DELETE FROM rack_placements WHERE asset_id = ?", list(aid))
          changes$unplaced <- changes$unplaced + 1L
          if (exists(".cops_asset_history_row", mode = "function"))
            tryCatch(.cops_asset_history_row(con, aid,
              "removed_from_inventory",
              list(hostname = hn, lifecycle_state = "discovered"),
              actor, "", now), error = function(e) NULL)
          .cops_lifecycle_set_tx(con, aid, "discovered", actor, op, now)
        } else if (tolower(cops_or_dash(a$lifecycle_state[1], "")) %in%
                   c("", "active")) {
          # Bound but unplaced — normalize any pre-v15 `active`/blank
          # marker to `discovered` (parked states are unreachable here:
          # the canonical frame never lists them).
          .cops_lifecycle_set_tx(con, aid, "discovered", actor,
                                 paste0(op, " — unplaced"), now)
        }
      }

      # --- removals: pre-frame assets absent from the mutated frame ----
      pre_aid <- as.character(frame0$agent_asset_id)
      pre_aid[is.na(pre_aid)] <- ""
      pre_ids <- unique(pre_aid[nzchar(pre_aid)])
      for (aid in setdiff(pre_ids, bound_ids)) {
        a <- assets[assets$asset_id == aid, , drop = FALSE]
        if (!nrow(a)) next
        kind <- tolower(cops_or_dash(a$asset_kind[1], "server"))
        has_agent <- nzchar(cops_or_dash(a$agent_id[1], ""))
        cops_registry_exec(con,
          "DELETE FROM rack_placements WHERE asset_id = ?", list(aid))
        # A parked asset is never resurrected by a frame write — only
        # cops_asset_recommission() brings it back.
        if (tolower(cops_or_dash(a$lifecycle_state[1], "")) %in%
            COPS_ASSET_LIFECYCLE_PARKED) next
        newst <- if (identical(kind, "server") && has_agent)
          "discovered" else "decommissioned"
        changes$removed <- changes$removed + 1L
        if (exists(".cops_asset_history_row", mode = "function"))
          tryCatch(.cops_asset_history_row(con, aid,
            "removed_from_inventory",
            list(hostname = cops_or_dash(a$canonical_hostname[1],
                   cops_or_dash(a$inventory_name[1], "")),
                 lifecycle_state = newst),
            actor, "", now), error = function(e) NULL)
        .cops_lifecycle_set_tx(con, aid, newst, actor,
                               paste0(op, " — row removed"), now)
      }

      # --- registered racks: placeholders upserted above; drop racks
      # that are neither placeholder-named in the mutated frame nor
      # holding placements.
      ph_names <- unique(mutated$rack[
        !nzchar(trimws(mutated$hostname)) & nzchar(trimws(mutated$rack))])
      placed_racks <- cops_registry_query(con,
        "SELECT DISTINCT rack FROM rack_placements")$rack
      regs <- cops_registry_query(con, "SELECT rack FROM racks")$rack
      for (rn in setdiff(regs, c(ph_names, placed_racks)))
        cops_registry_exec(con,
          "DELETE FROM racks WHERE rack = ?", list(rn))

      # All-or-nothing: any row error aborts the transaction — a partial
      # apply would leave DB, projection and CSV telling three different
      # stories while the UI reports failure.
      if (length(errors) || length(unmatched))
        stop(paste(c(errors,
          if (length(unmatched))
            sprintf("unmatched: %s",
                    paste(unique(unmatched), collapse = ", "))),
          collapse = "; "))
    })
    TRUE
  }, error = function(e) e)
  if (inherits(txn, "error"))
    return(list(ok = FALSE,
                error = paste("inventory apply failed:",
                              conditionMessage(txn))))

  # Projection refresh (own transaction), then the CSV export.
  tryCatch(cops_inventory_rows_refresh(con = con, force = TRUE),
           error = function(e) NULL)
  exp <- cops_racks_csv_export(con, path)
  report$csv_exported <- isTRUE(exp$ok)
  report$changed <- nrow(mutated) != nrow(pub) ||
    !identical(cops_inventory_csv_text(pub),
               cops_inventory_csv_text(mutated)) ||
    sum(unlist(changes)) > 0L
  report <- c(report, changes)
  if (!isTRUE(exp$ok)) {
    tryCatch(cops_audit_log("inventory_csv_export",
             target = basename(path), result = "error",
             reason = cops_or_dash(exp$error, "unknown"),
             actor = actor, email = FALSE), error = function(e) NULL)
    return(c(list(ok = TRUE, csv_exported = FALSE,
                  error = sprintf("placement saved; racks.csv export FAILED: %s",
                                  cops_or_dash(exp$error, "unknown"))),
             report))
  }
  cops_inventory_live_audit(report)
  tryCatch(cops_audit_log(op, actor = actor,
                          target = basename(path), result = "ok",
                          email = FALSE), error = function(e) NULL)
  c(list(ok = TRUE, csv_exported = TRUE), report)
}

#' ONE-TIME migration — never invoked from heartbeat/refresh runtime.
#' Reconciles pre-BMC-key inventory files: rows that predate the model
#' may share a hostname with a live agent while carrying a blank bmc_ip
#' (or sit as a duplicate appended pair).  dry_run defaults TRUE — an
#' operator must opt in explicitly (bin/cops-inventory-migrate).
#'
#'   blank-BMC row, hostname == live agent's -> write live BMC key in
#'   duplicate-hostname groups -> live-bound survivor absorbs the
#'   dropped row's blank operator fields (placement never lost)
cops_inventory_migrate_bmc_keys <- function(path = NULL, dry_run = TRUE,
                                            assets = NULL) {
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  if (!nzchar(path)) return(NULL)
  lock <- if (dry_run) NULL else cops_inventory_lock(path, timeout_s = 10)
  if (is.null(lock) && !dry_run) return(NULL)
  on.exit(if (!is.null(lock)) cops_inventory_unlock(lock))
  frame <- cops_inventory_csv_read(path)
  if (is.null(frame)) return(NULL)
  live <- cops_inventory_live_by_bmc(assets)
  live_by <- live$map
  report <- list(path = path, dry_run = isTRUE(dry_run),
                 rows = nrow(frame), changed = FALSE,
                 hostname_bound = character(0),
                 dup_merged = character(0),
                 collided_keys = live$collided_keys,
                 collisions = live$collisions)
  consumed <- new.env(parent = emptyenv())

  # Pass 1: BMC-key match — the live agent's identity onto its row.
  if (nrow(frame)) {
    for (i in seq_len(nrow(frame))) {
      nbmc <- cops_bmc_ip_normalize(frame$bmc_ip[i])
      if (is.na(nbmc)) next
      a <- live_by[[nbmc]]
      if (is.null(a)) next
      consumed[[nbmc]] <- TRUE
      hn <- cops_registry_str(a$os_hostname)
      if (is.na(hn) || !nzchar(hn)) hn <- cops_registry_str(a$inventory_name)
      if (!is.na(hn) && nzchar(hn)) frame$hostname[i] <- hn
      prof <- cops_profile_normalize(cops_registry_str(a$profile))
      if (!is.na(prof) && nzchar(prof) && prof != "auto")
        frame$profile[i] <- prof
      frame$bmc_ip[i] <- nbmc
    }
  }

  # Pass 2: hostname bind — a blank-BMC row named exactly like an
  # unclaimed live agent is that agent's pre-key row; the live BMC key
  # is written in.  Migration-only — runtime sync never does this.
  for (nbmc in setdiff(ls(live_by), ls(consumed))) {
    a <- live_by[[nbmc]]
    hn <- cops_registry_str(a$os_hostname)
    if (is.na(hn) || !nzchar(hn)) hn <- cops_registry_str(a$inventory_name)
    if (is.na(hn) || !nzchar(hn)) next
    hit <- which(!nzchar(trimws(frame$bmc_ip)) &
                 tolower(trimws(frame$hostname)) == tolower(hn))
    if (!length(hit)) next
    i <- hit[1L]
    frame$bmc_ip[i] <- nbmc
    prof <- cops_profile_normalize(cops_registry_str(a$profile))
    if (!is.na(prof) && nzchar(prof) && prof != "auto")
      frame$profile[i] <- prof
    consumed[[nbmc]] <- TRUE
    report$hostname_bound <- c(report$hostname_bound, hn)
  }

  # Pass 3: duplicate-hostname merge — one name per iteration; indices
  # recompute after every drop so a shrinking frame never shifts.
  if (nrow(frame)) {
    repeat {
      lchost <- tolower(trimws(frame$hostname))
      dup <- lchost[nzchar(lchost) & duplicated(lchost)]
      if (!length(dup)) break
      idx <- which(lchost == dup[1L])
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
      report$dup_merged <- c(report$dup_merged, dup[1L])
    }
  }

  before <- tryCatch(paste(readLines(path, warn = FALSE), collapse = "\n"),
                     error = function(e) "")
  report$changed <- !identical(before, cops_inventory_csv_text(frame))
  if (dry_run || !report$changed) return(report)
  tryCatch(file.copy(path, paste0(path, ".prev"), overwrite = TRUE),
           error = function(e) NULL)
  ok <- cops_inventory_write(frame, path)
  report$changed <- isTRUE(ok)
  for (nm in c("hostname_bound", "dup_merged"))
    if (length(report[[nm]]))
      tryCatch(cops_audit_log(paste0("inventory_migrate_", nm),
               target = paste(report[[nm]], collapse = ","),
               result = "ok", actor = "inventory-migrate", email = FALSE),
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
