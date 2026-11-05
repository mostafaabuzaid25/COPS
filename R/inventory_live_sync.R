# R/inventory_live_sync.R — registry-authoritative inventory mutation.
#
# MODEL (schema v16): the agent registry database is the authoritative
# store for rack placement and lifecycle — rack_placements holds one row
# per placed asset, assets carry lifecycle_state
# (discovered/commissioned/decommissioned), the bmc_user/bmc_check
# operator fields and the canonical operator BMC assignment
# (bmc_ip_assigned — agent-reported data stays on agent_bmc_ip), and
# racks holds registered empty racks.  racks.csv is a CONTROLLED EXPORT
# (4 columns: hostname,KH,RU,H) — reads that still need the file get the
# export; placement truth never lives there.
#
#   live agent facts ──> assets (heartbeat/enroll) ──> projection
#   operator writes  ──> cops_inventory_mutate() ──> DB txn -> project
#                              -> pending csv_sync_events row (same txn)
#                              -> cops_csv_sync_process() export drain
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
#' they reported a usable agent-detected BMC address.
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
#' names, all character, no derivation).  The current 4-column contract
#' (hostname,KH,RU,H — KH/RU/H map to rack/ru/height), its retired
#' 5-column predecessor, and the legacy 8-column file
#' (hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check) are all
#' understood for READS; writes always emit the 4-column artifact.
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
  # 4-column export aliases.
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
    # The live claim is the agent's reported BMC — frame$agent_bmc_ip
    # (v16).  bmc_ip is the assigned-first effective value and can
    # legitimately differ; fall back to it only for pre-v16 frames.
    has_agent_col <- "agent_bmc_ip" %in% names(frame)
    for (i in seq_len(nrow(frame))) {
      nbmc <- cops_bmc_ip_normalize(
        if (has_agent_col) frame$agent_bmc_ip[i] else frame$bmc_ip[i])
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
  if (dry_run) {
    cops_inventory_live_audit(report)
    return(report)
  }
  # Drain the durable outbox (claims pending/failed events for this
  # path, content-compares, exports only on a real diff, settles every
  # claimed event).  The allow_empty = FALSE guard lives inside the
  # processor: an automatic pass never writes an empty placement set
  # over a file that still places devices (pre-migration state).
  sync <- cops_csv_sync_process(path, con = con, lock = FALSE,
                                allow_empty = FALSE)
  report$csv_exported <- isTRUE(sync$ok)
  report$changed <- isTRUE(sync$exported)
  if (!isTRUE(sync$ok)) {
    report$error <- sync$error
    if (!isTRUE(sync$deferred))
      tryCatch(cops_audit_log("inventory_csv_export",
               target = basename(path), result = "error",
               reason = cops_or_dash(sync$error, ""),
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
              agent_bmc_ip, bmc_ip, bmc_ip_assigned FROM assets")
  hn <- tolower(trimws(cops_or_dash(hostname, "")))
  nb <- cops_bmc_ip_normalize(cops_or_dash(bmc_ip, ""))
  if (!is.na(nb)) {
    has_assigned <- "bmc_ip_assigned" %in% names(assets)
    hit <- which(vapply(seq_len(nrow(assets)), function(i) {
      a1 <- cops_bmc_ip_normalize(assets$agent_bmc_ip[i])
      a2 <- cops_bmc_ip_normalize(assets$bmc_ip[i])
      a3 <- if (has_assigned)
        cops_bmc_ip_normalize(assets$bmc_ip_assigned[i]) else NA_character_
      (!is.na(a1) && a1 == nb) || (!is.na(a2) && a2 == nb) ||
        (!is.na(a3) && a3 == nb)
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
                                  create_infra = FALSE, partial = FALSE) {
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
  # Operator-initiated mutations must out-wait the background write load —
  # merge passes, projection refreshes and heartbeat writes serialize on the
  # single SQLite writer slot, so the default 15 s busy window expired under
  # normal refresh traffic and surfaced as "database is locked" in the UI.
  tryCatch(DBI::dbExecute(con, "PRAGMA busy_timeout = 60000"),
           error = function(e) NULL)

  tm0 <- proc.time()[["elapsed"]]; timings <- list()
  tm <- function(name) {
    now <- proc.time()[["elapsed"]]
    timings[[name]] <<- round((now - tm0) * 1000, 1); tm0 <<- now
  }
  tm("lock")

  frame0 <- cops_inventory_frame_db(con)
  tm("frame_db")
  pub <- frame0[, COPS_INVENTORY_FILE_COLUMNS, drop = FALSE]
  before_rev <- tryCatch(cops_registry_sha256(
    cops_inventory_csv_text(pub)), error = function(e) "")

  mutated <- tryCatch(mutate(pub), error = function(e) e)
  tm("mutate_cb")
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

  # Structural validation of the staged frame (internal 8-column shape —
  # the validator speaks canonical columns, not the 4-col artifact).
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
  tm("validate")

  assets <- cops_registry_query(con,
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
            agent_bmc_ip, bmc_ip, bmc_ip_assigned,
            bmc_user, bmc_check, profile, cluster,
            asset_kind, lifecycle_state, agent_id
     FROM assets")
  now <- cops_registry_now()
  errors <- character(0)
  unmatched <- character(0)
  changes <- list(placed = 0L, unplaced = 0L, updated = 0L,
                  created = 0L, removed = 0L, racks = 0L)
  bound_ids <- character(0)
  placement_dirty <- FALSE   # any rack_placements row changed -> outbox

  # Write transactions race continuous collector sweeps on the same
  # registry.  Under WAL the upgrade can return SQLITE_BUSY_SNAPSHOT,
  # which the busy handler never retries — so lock failures retry here on
  # a fresh BEGIN (with jitter) until the file-lock budget is spent.
  txn_budget_s <- as.numeric(Sys.getenv("COPS_INVENTORY_TXN_BUDGET_S",
                                      "90"))
  txn_deadline <- Sys.time() + txn_budget_s
  txn <- NULL
  repeat {
    # Per-attempt accumulators — a rolled-back attempt must not leak
    # bindings/errors into the retry (duplicates would skip valid rows).
    errors <- character(0)
    unmatched <- character(0)
    changes <- list(placed = 0L, unplaced = 0L, updated = 0L,
                    created = 0L, removed = 0L, racks = 0L)
    bound_ids <- character(0)
    placement_dirty <- FALSE
    txn <- tryCatch({
    # BEGIN IMMEDIATE acquires the write lock up front and queues on
    # busy_timeout — a deferred BEGIN would read first and then fail
    # instantly with BUSY_SNAPSHOT when a collector commits mid-mutation.
    DBI::dbExecute(con, "BEGIN IMMEDIATE")
    tryCatch({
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
            # The 8-col frame's bmc cell IS the operator assignment —
            # mirror it into both columns so legacy reads stay correct.
            bmc_ip = if (is.na(nb)) row$bmc_ip else nb,
            bmc_ip_assigned = if (is.na(nb))
              cops_or_dash(row$bmc_ip, "") else nb,
            bmc_ip_assigned_at = now, bmc_ip_assigned_by = actor,
            bmc_user = row$bmc_user, bmc_check = row$bmc_check,
            asset_kind = "infra", lifecycle_state = "discovered",
            status = "inventory_only"), con = con)
          assets <- rbind(assets, data.frame(
            asset_id = aid, canonical_hostname = hn, os_hostname = "",
            inventory_name = hn, agent_bmc_ip = "",
            bmc_ip = row$bmc_ip,
            bmc_ip_assigned = if (is.na(nb)) "" else nb,
            bmc_user = row$bmc_user,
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
        cur_hn <- cops_or_dash(a$inventory_name[1], "")
        if (!nzchar(cur_hn)) cur_hn <- cops_or_dash(a$canonical_hostname[1], "")
        if (!nzchar(cur_hn)) cur_hn <- cops_or_dash(a$os_hostname[1], "")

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
        # The bmc cell is the OPERATOR ASSIGNMENT (assets.bmc_ip_assigned,
        # mirrored to assets.bmc_ip).  The agent-reported value lives on
        # agent_bmc_ip and is never the cell's authority.
        asg <- cops_bmc_ip_normalize(cops_or_dash(a$bmc_ip_assigned[1],
                                                ""))
        if (is.na(asg)) asg <- op_bmc   # pre-backfill rows
        # Effective BMC: assigned -> agent-reported -> legacy mirror.
        # A cell that merely echoes the current effective value is NOT
        # an operator change — skip the clash/assignment block entirely.
        # Without this guard, two live agents colliding on one
        # agent_bmc_ip would make EVERY frame write fail (each projected
        # row claims the other's address).
        eff_bmc <- asg
        if (is.na(eff_bmc)) eff_bmc <- ag_bmc
        if (is.na(eff_bmc)) eff_bmc <- op_bmc
        cell_unchanged <- !is.na(nb) && !is.na(eff_bmc) &&
          identical(nb, eff_bmc)
        if (!is.na(nb) && !cell_unchanged) {
          if (!is.na(ag_bmc) && !identical(nb, ag_bmc) &&
              (is.na(asg) || !identical(nb, asg))) {
            errors <- c(errors, sprintf(paste0(
              "%s: bmc_ip %s conflicts with agent-reported %s — assign ",
              "an override via the BMC-assignment API, not the row cell"),
              hn, nb, ag_bmc))
            next
          }
          # One address, one device: refuse when ANOTHER asset already
          # claims the value through any BMC column.
          others <- assets$asset_id != aid
          if (any(others)) {
            clash <- which(others & vapply(seq_len(nrow(assets)),
              function(j) {
                c1 <- cops_bmc_ip_normalize(assets$agent_bmc_ip[j])
                c2 <- cops_bmc_ip_normalize(assets$bmc_ip_assigned[j])
                c3 <- cops_bmc_ip_normalize(assets$bmc_ip[j])
                (!is.na(c1) && c1 == nb) || (!is.na(c2) && c2 == nb) ||
                  (!is.na(c3) && c3 == nb)
              }, logical(1)))
            if (length(clash)) {
              errors <- c(errors, sprintf(
                "%s: bmc_ip %s is already claimed by asset %s",
                hn, nb, assets$asset_id[clash[1]]))
              next
            }
          }
          if (is.na(asg) || !identical(nb, asg) ||
              is.na(op_bmc) || !identical(nb, op_bmc)) {
            upd$bmc_ip <- nb
            upd$bmc_ip_assigned <- nb
            upd$bmc_ip_assigned_at <- now
            upd$bmc_ip_assigned_by <- actor
            upd$bmc_ip_verified_at <-
              if (!is.na(ag_bmc) && identical(nb, ag_bmc)) now else ""
          }
        } else if (is.na(nb) && !is.na(asg)) {
          # An explicitly blank cell clears the operator assignment —
          # agent-reported data (agent_bmc_ip) is never cleared here.
          # (cell_unchanged rows never reach this branch.)
          upd$bmc_ip <- ""
          upd$bmc_ip_assigned <- ""
          upd$bmc_ip_assigned_at <- ""
          upd$bmc_ip_assigned_by <- ""
          upd$bmc_ip_verified_at <- ""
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
                                       actor, op, now,
                                       queue_event = FALSE)
          if (!isTRUE(ps$ok)) {
            errors <- c(errors, sprintf(
              "%s: RU span %s U%d-%d overlaps %s", hn, rack,
              ru_i - h_i + 1L, ru_i,
              paste(cops_placement_conflict_labels(con, ps$conflict),
                    collapse = ",")))
            next
          }
          changes$placed <- changes$placed + 1L
          # Only a real placement delta queues the export — a row that
          # re-asserts identical rack/ru/height (e.g. a profile-only row
          # edit) must not dirty the outbox.
          if (isTRUE(ps$changed)) placement_dirty <- TRUE
          if (exists(".cops_asset_history_row", mode = "function"))
            tryCatch(.cops_asset_history_row(con, aid,
              if (placed_now) "rack_moved" else "commissioned",
              list(hostname = hn, rack = rack, ru = ru, height = row$height,
                   lifecycle_state = "commissioned"),
              actor, "", now), error = function(e) NULL)
          .cops_lifecycle_set_tx(con, aid, "commissioned", actor,
                                 op, now, queue_event = FALSE)
        } else if (placed_now) {
          cops_registry_exec(con,
            "DELETE FROM rack_placements WHERE asset_id = ?", list(aid))
          changes$unplaced <- changes$unplaced + 1L
          placement_dirty <- TRUE
          if (exists(".cops_asset_history_row", mode = "function"))
            tryCatch(.cops_asset_history_row(con, aid,
              "removed_from_inventory",
              list(hostname = hn, lifecycle_state = "discovered"),
              actor, "", now), error = function(e) NULL)
          .cops_lifecycle_set_tx(con, aid, "discovered", actor, op, now,
                                 queue_event = FALSE)
        } else if (tolower(cops_or_dash(a$lifecycle_state[1], "")) %in%
                   c("", "active")) {
          # Bound but unplaced — normalize any pre-v15 `active`/blank
          # marker to `discovered` (parked states are unreachable here:
          # the canonical frame never lists them).
          .cops_lifecycle_set_tx(con, aid, "discovered", actor,
                                 paste0(op, " — unplaced"), now,
                                 queue_event = FALSE)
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
        n_rm <- cops_registry_exec(con,
          "DELETE FROM rack_placements WHERE asset_id = ?", list(aid))
        if (isTRUE(n_rm > 0L)) placement_dirty <- TRUE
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
                               paste0(op, " — row removed"), now,
                               queue_event = FALSE)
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

      # Durable outbox (v16): exactly one pending csv_sync_events row
      # commits WITH the placement writes — a crashed or failed export
      # is replayed by the drain, never silently lost.  A failure that
      # reaches the stop() below rolls the event back with the write.
      if (isTRUE(placement_dirty))
        .cops_csv_sync_event_tx(con, path, actor, op)

      # All-or-nothing for targeted/UI mutations: any row error aborts the
      # transaction — a partial apply would leave DB, projection and CSV
      # telling three different stories while the UI reports failure.
      # File-import callers (partial=TRUE) instead commit the valid rows
      # and report the skipped ones — the inventory must stay mutable.
      if (!partial && (length(errors) || length(unmatched)))
        stop(paste(c(errors,
          if (length(unmatched))
            sprintf("unmatched: %s",
                    paste(unique(unmatched), collapse = ", "))),
          collapse = "; "))
      DBI::dbExecute(con, "COMMIT")
    }, error = function(e) {
      tryCatch(DBI::dbExecute(con, "ROLLBACK"),
               error = function(e2) NULL)
      stop(e)
    })
    TRUE
  }, error = function(e) e)
    if (!inherits(txn, "error")) break
    if (!grepl("database is locked|database is busy|SQLITE_BUSY",
               conditionMessage(txn)) || Sys.time() >= txn_deadline)
      break
    # Fresh transaction attempt after a short jittered wait — the prior
    # snapshot is released, so a retry escapes the BUSY_SNAPSHOT window.
    Sys.sleep(stats::runif(1L, 0.3, 0.9))
  }
  tm("apply_txn")
  if (inherits(txn, "error"))
    return(list(ok = FALSE,
                error = paste("inventory apply failed:",
                              conditionMessage(txn))))

  # Projection refresh (own transaction), then the CSV export through
  # the outbox drain — the queued event settles 'done' on success or
  # 'failed' (retryable by maintenance/--sync) on error.  Explicit
  # operator mutations may legitimately write an empty file, so
  # allow_empty = TRUE here.
  tryCatch(cops_inventory_rows_refresh(con = con, force = TRUE),
           error = function(e) NULL)
  tm("projection")
  sync <- cops_csv_sync_process(path, con = con, lock = FALSE,
                                allow_empty = TRUE)
  tm("csv_export")
  report$csv_exported <- isTRUE(sync$ok)
  report$changed <- nrow(mutated) != nrow(pub) ||
    !identical(cops_inventory_csv_text(pub),
               cops_inventory_csv_text(mutated)) ||
    sum(unlist(changes)) > 0L
  report <- c(report, changes)
  if (partial && (length(errors) || length(unmatched)))
    report$skipped <- list(errors = errors,
                           unmatched = unique(unmatched))
  tm("total")
  report$timings_ms <- timings
  if (!isTRUE(sync$ok)) {
    tryCatch(cops_audit_log("inventory_csv_export",
             target = basename(path), result = "error",
             reason = cops_or_dash(sync$error, "unknown"),
             actor = actor, email = FALSE), error = function(e) NULL)
    return(c(list(ok = TRUE, csv_exported = FALSE,
                  error = sprintf("placement saved; racks.csv export FAILED: %s",
                                  cops_or_dash(sync$error, "unknown"))),
             report))
  }
  cops_inventory_live_audit(report)
  tryCatch(cops_audit_log(op, actor = actor,
                          target = basename(path), result = "ok",
                          email = FALSE), error = function(e) NULL)
  c(list(ok = TRUE, csv_exported = TRUE), report)
}

# ---------------------------------------------------------------------------
# Targeted single-asset mutation — the fast path of the canonical write
# ---------------------------------------------------------------------------
#
# cops_inventory_mutate_asset() applies ONE record change through the
# same write authority as cops_inventory_mutate() — same inventory lock,
# same transaction helpers, same outbox event + export drain, same
# placement/lifecycle/history semantics — without the whole-frame work
# the bulk contract needs: no frame hydrate, no per-row rebind loop, no
# staged-file validation, no full-projection rebuild.  A committed write
# still surfaces pending export as csv_exported = FALSE, never silent
# success.
#
# Resolution precedence matches the funnel's bind: a normalized BMC key
# claims first (with exact-hostname narrowing on multi-claim), then
# unique case-insensitive hostname/alias.  `asset_id` resolves directly.
# With no BMC key, candidate rows are SQL-prefiltered (every claimant
# the binder could select); WITH a BMC key the claimant set is computed
# over all stored BMC spellings — same verdict as the full-table bind.
#
# `row`        named list of file-column values (hostname, rack, ru,
#              height, profile, bmc_ip, bmc_user, bmc_check) — the
#              replacement record, same contract as one funnel row.
# `remove`     TRUE applies the funnel's row-removal semantics.
# `expected`   optional named list of field values observed at edit
#              time — each named field is compared against the CURRENT
#              record inside the lock (the expected-revision check); a
#              mismatch aborts with a "CONFLICT:" error so a stale editor
#              never silently overwrites a concurrent write.
# `expected_fields`  optional subset limiting which expected names
#              participate (live-bound rows check operator fields only).
# `live_bound` TRUE = live-row save semantics: hostname/profile/bmc_ip
#              re-assert from the asset record (agent-owned), never from
#              the staged row; `live_keys`/`live_hosts` (the freshly
#              computed claim sets) preserve the gained/lost live-claim
#              conflict contract.
# `must_create` TRUE refuses when the target already resolves — the
#              add-row duplicate-hostname contract.
# `inherit_blank`  fields whose blank cell keeps the current value
#              instead of clearing (commission carryover).
cops_inventory_mutate_asset <- function(path,
                                        asset_id = NULL,
                                        hostname = NULL,
                                        bmc_ip = NULL,
                                        row = NULL,
                                        remove = FALSE,
                                        expected = NULL,
                                        expected_fields = NULL,
                                        live_bound = FALSE,
                                        live_keys = character(0),
                                        live_hosts = character(0),
                                        must_create = FALSE,
                                        inherit_blank = character(0),
                                        missing_conflict = FALSE,
                                        strict_bmc = FALSE,
                                        actor = "operator",
                                        op = "inventory_mutation",
                                        create_infra = FALSE) {
  timings <- list()
  t_start <- proc.time()[["elapsed"]]; tm0 <- t_start
  tmark <- function(name) {
    now <- proc.time()[["elapsed"]]
    timings[[name]] <<- round((now - tm0) * 1000, 1); tm0 <<- now
  }
  # Segments measure since the previous mark; "total" anchors to entry.
  ttotal <- function() {
    timings[["total"]] <<- round(
      (proc.time()[["elapsed"]] - t_start) * 1000, 1)
  }
  created <- FALSE
  fail <- function(msg) {
    # A rejected mutation must not leave the create_infra seed behind —
    # it is written before the main txn opens, so roll it back here.
    if (isTRUE(created)) {
      tryCatch(cops_registry_exec(con,
        "DELETE FROM assets WHERE asset_id = ?", list(aid)),
        error = function(e) NULL)
      created <<- FALSE
    }
    ttotal()
    list(ok = FALSE, changed = FALSE, csv_exported = FALSE,
         error = msg, timings_ms = timings)
  }
  if (!nzchar(path %||% "")) return(fail("no path"))
  if (exists("cops_fixture_guard", mode = "function"))
    cops_fixture_guard(extra_paths = path)
  lock <- cops_inventory_lock(path, timeout_s = 10)
  if (is.null(lock)) return(fail("inventory busy"))
  on.exit(cops_inventory_unlock(lock))
  tmark("lock")

  con <- tryCatch({ c <- cops_registry_db(); cops_registry_init(c); c },
                  error = function(e) NULL)
  if (is.null(con)) return(fail("registry unavailable"))
  on.exit(cops_registry_close(con), add = TRUE)
  tryCatch(DBI::dbExecute(con, "PRAGMA busy_timeout = 60000"),
           error = function(e) NULL)
  now <- cops_registry_now()

  # --- resolve the target -------------------------------------------------
  hn0 <- trimws(cops_or_dash(hostname, ""))
  nb0 <- cops_bmc_ip_normalize(bmc_ip)
  rec <- NULL; aid <- NULL
  if (!is.null(asset_id) && nzchar(cops_or_dash(asset_id, ""))) {
    aid <- as.character(asset_id)
    rec <- .cops_inventory_record(con, aid)
    if (is.null(rec)) return(fail(paste0("unmatched: ", aid)))
  } else if (!is.na(nb0)) {
    # BMC-keyed bind — funnel precedence: normalized BMC claims first.
    claimants <- .cops_bmc_claimants(con, nb0)
    if (length(claimants) == 1L) {
      aid <- claimants
    } else if (length(claimants) > 1L) {
      # Multi-claimant BMC key: an exact hostname narrows, else ambiguous.
      if (nzchar(hn0)) {
        cl <- cops_registry_query(con, sprintf(
          "SELECT asset_id, canonical_hostname, os_hostname,
                  inventory_name FROM assets
           WHERE asset_id IN (%s)",
          paste(rep("?", length(claimants)), collapse = ",")),
          as.list(claimants))
        eq <- tolower(trimws(hn0))
        nar <- cl$asset_id[
          tolower(trimws(cl$canonical_hostname)) == eq |
          tolower(trimws(cl$os_hostname)) == eq |
          tolower(trimws(cl$inventory_name)) == eq]
        if (length(nar) == 1L) aid <- nar
      }
      if (is.null(aid))
        return(fail(sprintf("ambiguous: bmc_ip %s claims %d assets",
                            nb0, length(claimants))))
    }
    if (is.null(aid) && nzchar(hn0)) {
      cand <- .cops_inventory_bind_candidates(con, hn0, NULL)
      hit <- .cops_inventory_bind_asset(con, hn0, NULL, assets = cand)
      if (isTRUE(hit$ambiguous))
        return(fail(paste0("ambiguous: ", hit$reason)))
      aid <- hit$asset_id
    }
    if (is.null(aid)) {
      if (!isTRUE(create_infra))
        return(fail(if (isTRUE(missing_conflict))
          "CONFLICT: row removed by another writer"
          else paste0("unmatched: ",
                      if (nzchar(hn0)) hn0 else nb0)))
    } else {
      if (isTRUE(must_create))
        return(fail("CONFLICT: hostname already exists"))
      rec <- .cops_inventory_record(con, aid)
    }
  } else if (nzchar(hn0)) {
    cand <- .cops_inventory_bind_candidates(con, hn0, NULL)
    hit <- .cops_inventory_bind_asset(con, hn0, NULL, assets = cand)
    if (isTRUE(hit$ambiguous))
      return(fail(paste0("ambiguous: ", hit$reason)))
    aid <- hit$asset_id
    if (!is.null(aid)) {
      if (isTRUE(must_create))
        return(fail("CONFLICT: hostname already exists"))
      rec <- .cops_inventory_record(con, aid)
    } else if (!isTRUE(create_infra)) {
      return(fail(if (isTRUE(missing_conflict))
        "CONFLICT: row removed by another writer"
        else paste0("unmatched: ", hn0)))
    }
  } else {
    return(fail("no target: asset_id, hostname or bmc_ip required"))
  }
  tmark("resolve")

  # --- create_infra: seed the agent-less asset like the funnel ----------
  if (is.null(rec) && isTRUE(create_infra)) {
    row <- row %||% list()
    if (!nzchar(hn0)) hn0 <- trimws(as.character(row$hostname %||% ""))
    if (!nzchar(hn0)) return(fail("invalid row: blank hostname"))
    aid <- cops_asset_new_id(seed = paste0("infra:", tolower(hn0)))
    nb <- cops_bmc_ip_normalize(row$bmc_ip)
    cops_registry_upsert_asset(list(
      asset_id = aid, inventory_name = hn0, canonical_hostname = hn0,
      profile = if (exists("cops_profile_normalize"))
        cops_profile_normalize(row$profile) else row$profile,
      bmc_ip = if (is.na(nb)) row$bmc_ip else nb,
      bmc_ip_assigned = if (is.na(nb)) cops_or_dash(row$bmc_ip, "") else nb,
      bmc_ip_assigned_at = now, bmc_ip_assigned_by = actor,
      bmc_user = row$bmc_user, bmc_check = row$bmc_check,
      asset_kind = "infra", lifecycle_state = "discovered",
      status = "inventory_only"), con = con)
    rec <- .cops_inventory_record(con, aid)
    created <- TRUE
    tmark("create_infra")
  }

  # --- expected-value check (the revision contract) ----------------------
  if (!is.null(expected) && length(expected)) {
    fields <- names(expected)
    if (!is.null(expected_fields))
      fields <- intersect(fields, expected_fields)
    for (f in fields) {
      cur <- cops_or_dash(as.character(rec[[f]] %||% ""), "")
      if (!identical(cur,
                     cops_or_dash(as.character(expected[[f]] %||% ""), "")))
        return(fail(paste0("CONFLICT: row changed since opened (", f, ")")))
    }
  }
  # Live-claim boundary — the same contract cops_inventory_snapshot_check
  # enforces against the frame.  Runs unconditionally: empty claim sets
  # mean "not live", which is exactly what a stale live-bound snapshot
  # must conflict against.
  nb_claim <- cops_bmc_ip_normalize(rec$agent_bmc_ip)
  if (is.na(nb_claim)) nb_claim <- cops_bmc_ip_normalize(rec$bmc_ip)
  claim <- (!is.na(nb_claim) && nb_claim %in% live_keys) ||
    (is.na(nb_claim) &&
     tolower(trimws(rec$hostname)) %in% live_hosts)
  if (isTRUE(live_bound) && !claim)
    return(fail(paste0("CONFLICT: row is no longer live-bound; ",
                       "identity fields are now operator-managed")))
  if (!isTRUE(live_bound) && claim)
    return(fail(paste0("CONFLICT: row became live-bound; hostname, ",
                       "profile and BMC are now agent-owned")))
  tmark("expected_check")

  row <- row %||% list()
  if (isTRUE(live_bound)) {
    row$hostname <- cops_or_dash(rec$hostname, "")
    row$profile  <- cops_or_dash(rec$profile, "auto")
    row$bmc_ip   <- cops_or_dash(rec$bmc_ip, "")
  }
  for (f in inherit_blank) {
    v <- row[[f]] %||% ""
    if (!nzchar(trimws(as.character(v))))
      row[[f]] <- cops_or_dash(rec[[f]], "")
  }

  # --- the write: one transaction, same helpers as the funnel ------------
  report <- list(placed = 0L, unplaced = 0L, updated = 0L,
                 created = if (created) 1L else 0L,
                 removed = 0L, racks = 0L)
  placement_dirty <- FALSE
  txn <- tryCatch({
    DBI::dbWithTransaction(con, {
      placed_now <- nrow(cops_registry_query(con,
        "SELECT 1 FROM rack_placements WHERE asset_id = ?",
        list(aid))) > 0L
      cur_lc <- tolower(cops_registry_str(rec$lifecycle_state))

      if (isTRUE(remove)) {
        n_rm <- cops_registry_exec(con,
          "DELETE FROM rack_placements WHERE asset_id = ?",
          list(aid))
        if (isTRUE(n_rm > 0L)) placement_dirty <- TRUE
        # A parked asset is never resurrected by a row removal — only
        # cops_asset_recommission() brings it back.
        if (!cur_lc %in% COPS_ASSET_LIFECYCLE_PARKED) {
          newst <- if (identical(cops_registry_str(rec$asset_kind),
                                 "server") &&
                       nzchar(cops_registry_str(rec$agent_id)))
            "discovered" else "decommissioned"
          report$removed <- report$removed + 1L
          if (exists(".cops_asset_history_row", mode = "function"))
            tryCatch(.cops_asset_history_row(con, aid,
              "removed_from_inventory",
              list(hostname = cops_or_dash(rec$hostname, ""),
                   lifecycle_state = newst),
              actor, "", now), error = function(e) NULL)
          .cops_lifecycle_set_tx(con, aid, newst, actor,
                                 paste0(op, " — row removed"), now,
                                 queue_event = FALSE)
        }
      } else {

      hn <- trimws(as.character(row$hostname %||% ""))
      if (!nzchar(hn)) stop("invalid row: blank hostname")
      kind <- tolower(cops_or_dash(rec$asset_kind, "server"))
      cur_hn <- cops_or_dash(rec$inventory_name, "")
      if (!nzchar(cur_hn)) cur_hn <- cops_or_dash(rec$canonical_hostname, "")
      if (!nzchar(cur_hn)) cur_hn <- cops_or_dash(rec$os_hostname, "")

      if (!identical(tolower(hn), tolower(cur_hn))) {
        if (identical(kind, "server"))
          stop(sprintf(
            "%s: hostname is agent-owned for server assets (asset %s)",
            hn, aid))
        clash <- .cops_inventory_bind_candidates(con, hn, NULL)
        clash <- clash[clash$asset_id != aid, , drop = FALSE]
        if (nrow(clash)) stop("CONFLICT: hostname already exists")
        cops_registry_upsert_asset(list(asset_id = aid,
          canonical_hostname = hn, inventory_name = hn), con = con)
        if (exists(".cops_asset_history_row", mode = "function"))
          tryCatch(.cops_asset_history_row(con, aid, "hostname_changed",
            list(hostname = hn, lifecycle_state =
                   cops_or_dash(rec$lifecycle_state, "")),
            actor, "", now), error = function(e) NULL)
      }
      # (rename writes both name columns, same as the funnel)

      # Operator-editable fields -> asset (funnel semantics: blank
      # profile keeps current; blank/invalid BMC clears the operator
      # assignment, never the agent-reported value).
      upd <- list(asset_id = aid)
      row_prof <- trimws(as.character(row$profile %||% ""))
      cur_prof <- cops_or_dash(rec$profile, "")
      if (nzchar(row_prof)) {
        np <- if (exists("cops_profile_normalize"))
          cops_profile_normalize(row_prof) else row_prof
        if (!identical(np, cur_prof)) upd$profile <- np
      }
      cell_bmc <- trimws(as.character(row$bmc_ip %||% ""))
      nb <- cops_bmc_ip_normalize(cell_bmc)
      if (isTRUE(strict_bmc) && nzchar(cell_bmc) && is.na(nb))
        stop(sprintf("'%s' is not a valid BMC IP.", cell_bmc))
      ag_bmc <- cops_bmc_ip_normalize(rec$agent_bmc_ip)
      op_bmc <- cops_bmc_ip_normalize(rec$bmc_ip_mirror)
      asg <- cops_bmc_ip_normalize(cops_or_dash(rec$bmc_ip_assigned, ""))
      if (is.na(asg)) asg <- op_bmc
      eff_bmc <- asg
      if (is.na(eff_bmc)) eff_bmc <- ag_bmc
      if (is.na(eff_bmc)) eff_bmc <- op_bmc
      cell_unchanged <- !is.na(nb) && !is.na(eff_bmc) &&
        identical(nb, eff_bmc)
      if (!is.na(nb) && !cell_unchanged) {
        if (!is.na(ag_bmc) && !identical(nb, ag_bmc) &&
            (is.na(asg) || !identical(nb, asg)))
          stop(sprintf(paste0(
            "%s: bmc_ip %s conflicts with agent-reported %s — assign ",
            "an override via the BMC-assignment API, not the row cell"),
            hn, nb, ag_bmc))
        others <- .cops_bmc_claimants(con, nb)
        others <- others[others != aid]
        if (length(others))
          stop(sprintf("%s: bmc_ip %s is already claimed by asset %s",
                       hn, nb, others[1]))
        if (is.na(asg) || !identical(nb, asg) ||
            is.na(op_bmc) || !identical(nb, op_bmc)) {
          upd$bmc_ip <- nb
          upd$bmc_ip_assigned <- nb
          upd$bmc_ip_assigned_at <- now
          upd$bmc_ip_assigned_by <- actor
          upd$bmc_ip_verified_at <-
            if (!is.na(ag_bmc) && identical(nb, ag_bmc)) now else ""
        }
      } else if (is.na(nb) && !is.na(asg)) {
        upd$bmc_ip <- ""
        upd$bmc_ip_assigned <- ""
        upd$bmc_ip_assigned_at <- ""
        upd$bmc_ip_assigned_by <- ""
        upd$bmc_ip_verified_at <- ""
      }
      for (f in c("bmc_user", "bmc_check")) {
        nv <- trimws(as.character(row[[f]] %||% ""))
        if (!identical(nv, cops_or_dash(rec[[f]], ""))) upd[[f]] <- nv
      }
      if (length(upd) > 1L) {
        cops_registry_upsert_asset(upd, con = con)
        report$updated <- report$updated + 1L
      }

      # Placement — same branch logic, same parked guard, same helper.
      rack <- trimws(as.character(row$rack %||% ""))
      ru <- trimws(as.character(row$ru %||% ""))
      if (nzchar(rack) && nzchar(ru)) {
        if (cur_lc %in% COPS_ASSET_LIFECYCLE_PARKED)
          stop(sprintf("%s: asset %s is %s — recommission before placing",
                       hn, aid, cur_lc))
        ru_i <- suppressWarnings(as.integer(ru))
        h_i <- suppressWarnings(as.integer(
          as.character(row$height %||% "")))
        if (is.na(ru_i))
          stop(sprintf(
            "%s: non-integer ru '%s' (bay-shaped placements are not supported)",
            hn, ru))
        if (is.na(h_i) || h_i < 1L) h_i <- 1L
        rk <- cops_registry_query(con,
          "SELECT height FROM racks WHERE rack = ?", list(rack))
        if (nrow(rk)) {
          rk_h <- suppressWarnings(as.integer(rk$height[1]))
          if (!is.na(rk_h) && rk_h > 0L && ru_i > rk_h)
            stop(sprintf(
              "%s: U%d exceeds registered %s height %d",
              hn, ru_i, rack, rk_h))
        }
        ps <- .cops_placement_set_tx(con, aid, rack, ru_i, h_i,
                                     actor, op, now,
                                     queue_event = FALSE)
        if (!isTRUE(ps$ok))
          stop(sprintf("%s: RU span %s U%d-%d overlaps %s", hn, rack,
                       ru_i - h_i + 1L, ru_i,
                       paste(cops_placement_conflict_labels(con, ps$conflict),
                             collapse = ",")))
        report$placed <- report$placed + 1L
        # Only a real placement delta queues the export — and only a
        # real delta writes history (no redundant audit for re-asserts).
        if (isTRUE(ps$changed)) {
          placement_dirty <- TRUE
          if (exists(".cops_asset_history_row", mode = "function"))
            tryCatch(.cops_asset_history_row(con, aid,
              if (placed_now) "rack_moved" else "commissioned",
              list(hostname = hn, rack = rack, ru = ru,
                   height = as.character(row$height %||% ""),
                   lifecycle_state = "commissioned"),
              actor, "", now), error = function(e) NULL)
        }
        .cops_lifecycle_set_tx(con, aid, "commissioned", actor,
                               op, now, queue_event = FALSE)
      } else if (placed_now) {
        cops_registry_exec(con,
          "DELETE FROM rack_placements WHERE asset_id = ?",
          list(aid))
        report$unplaced <- report$unplaced + 1L
        placement_dirty <- TRUE
        if (exists(".cops_asset_history_row", mode = "function"))
          tryCatch(.cops_asset_history_row(con, aid,
            "removed_from_inventory",
            list(hostname = hn, lifecycle_state = "discovered"),
            actor, "", now), error = function(e) NULL)
        .cops_lifecycle_set_tx(con, aid, "discovered", actor, op, now,
                               queue_event = FALSE)
      } else if (cur_lc %in% c("", "active")) {
        .cops_lifecycle_set_tx(con, aid, "discovered", actor,
                               paste0(op, " — unplaced"), now,
                               queue_event = FALSE)
      }

      } # end else (non-remove)

      if (placement_dirty)
        .cops_csv_sync_event_tx(con, path, actor, op)
      invisible(TRUE)
    })
    TRUE
  }, error = function(e) e)
  tmark("apply_txn")
  if (inherits(txn, "error"))
    return(fail(conditionMessage(txn)))

  # --- projection: targeted upsert, full-refresh fallback on collision ---
  audit <- function(action, reason, context = "")
    tryCatch(cops_audit_log(action, target = context,
             reason = reason, result = "info",
             actor = actor, email = FALSE), error = function(e) NULL)
  proj_ok <- tryCatch(
    .cops_inventory_row_upsert(con, aid, now = now, audit = audit),
    error = function(e) FALSE)
  if (!isTRUE(proj_ok))
    tryCatch(cops_inventory_rows_refresh(con = con, force = TRUE),
             error = function(e) NULL)
  tmark("projection")

  # --- durable outbox drain (same as the funnel) --------------------------
  sync <- cops_csv_sync_process(path, con = con, lock = FALSE,
                                allow_empty = TRUE)
  tmark("csv_export")
  csv_exported <- if (placement_dirty) isTRUE(sync$ok) else TRUE
  if (!csv_exported)
    tryCatch(cops_audit_log("inventory_csv_export",
             target = basename(path), result = "error",
             reason = cops_or_dash(sync$error, "unknown"),
             actor = actor, email = FALSE), error = function(e) NULL)
  tryCatch(cops_audit_log(op, actor = actor,
                          target = basename(path), result = "ok",
                          email = FALSE), error = function(e) NULL)
  rec2 <- .cops_inventory_record(con, aid)
  ttotal()
  c(list(ok = TRUE, changed = TRUE,
         csv_exported = csv_exported,
         error = if (!csv_exported)
           sprintf("placement saved; racks.csv export FAILED: %s",
                   cops_or_dash(sync$error, "unknown")) else NULL,
         asset_id = aid,
         hostname = cops_or_dash(rec2$hostname, ""),
         placement = list(rack = cops_or_dash(rec2$rack, ""),
                          ru = cops_or_dash(rec2$ru, ""),
                          height = cops_or_dash(rec2$height, "")),
         revision = cops_inventory_record_rev(rec2),
         timings_ms = timings), report)
}

#' Asset_ids whose normalized BMC identity equals `nb` across any of the
#' three stored BMC columns — the claimant set the funnel's bind scans
#' for, computed by normalizing only the DISTINCT stored spellings.
.cops_bmc_claimants <- function(con, nb) {
  df <- cops_registry_query(con,
    "SELECT asset_id, agent_bmc_ip, bmc_ip, bmc_ip_assigned FROM assets
      WHERE COALESCE(agent_bmc_ip,'') != ''
         OR COALESCE(bmc_ip,'') != ''
         OR COALESCE(bmc_ip_assigned,'') != ''")
  if (!nrow(df)) return(character(0))
  vals <- unique(c(as.character(df$agent_bmc_ip),
                   as.character(df$bmc_ip),
                   as.character(df$bmc_ip_assigned)))
  vals <- vals[!is.na(vals) & nzchar(vals)]
  if (!length(vals)) return(character(0))
  norm <- vapply(vals, cops_bmc_ip_normalize, character(1),
                 USE.NAMES = TRUE)
  hitv <- names(norm)[!is.na(norm) & norm == nb]
  if (!length(hitv)) return(character(0))
  unique(df$asset_id[df$agent_bmc_ip %in% hitv |
                     df$bmc_ip %in% hitv |
                     df$bmc_ip_assigned %in% hitv])
}

#' Candidate rows for a targeted hostname bind — every asset the binder
#' could claim by name or alias (any name column, or an active alias).
#' The frame carries the same columns a full scan feeds
#' .cops_inventory_bind_asset(), so verdicts are identical.
.cops_inventory_bind_candidates <- function(con, hostname = NULL,
                                            bmc_ip = NULL) {
  hn <- tolower(trimws(cops_or_dash(hostname, "")))
  nb <- cops_bmc_ip_normalize(bmc_ip)
  nb <- if (is.na(nb)) "" else nb
  raw <- trimws(cops_or_dash(bmc_ip, ""))
  where <- character(0); params <- list()
  if (nzchar(hn)) {
    where <- c(where, "(lower(TRIM(COALESCE(canonical_hostname,''))) = ?
                       OR lower(TRIM(COALESCE(inventory_name,''))) = ?
                       OR lower(TRIM(COALESCE(os_hostname,''))) = ?
                       OR asset_id IN (SELECT asset_id FROM aliases
                         WHERE active = 1 AND lower(TRIM(alias)) = ?))")
    params <- c(params, list(hn, hn, hn, hn))
  }
  for (v in unique(c(nb, raw)[nzchar(c(nb, raw))])) {
    where <- c(where, "(lower(TRIM(COALESCE(agent_bmc_ip,''))) = ?
                       OR lower(TRIM(COALESCE(bmc_ip,''))) = ?
                       OR lower(TRIM(COALESCE(bmc_ip_assigned,''))) = ?)")
    params <- c(params, list(tolower(v), tolower(v), tolower(v)))
  }
  empty <- data.frame(asset_id = character(0),
    canonical_hostname = character(0), os_hostname = character(0),
    inventory_name = character(0), agent_bmc_ip = character(0),
    bmc_ip = character(0), bmc_ip_assigned = character(0),
    bmc_user = character(0), bmc_check = character(0),
    profile = character(0), cluster = character(0),
    asset_kind = character(0), lifecycle_state = character(0),
    agent_id = character(0), stringsAsFactors = FALSE)
  if (!length(where)) return(empty)
  cops_registry_query(con, sprintf(
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
            agent_bmc_ip, bmc_ip, bmc_ip_assigned, bmc_user, bmc_check,
            profile, cluster, asset_kind, lifecycle_state, agent_id
       FROM assets WHERE %s",
    paste(where, collapse = " OR ")), params)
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
#' bmc_ip (the assigned-first effective value) + agent_bmc_ip (the
#' agent-reported detection); the search itself covers hostname plus
#' all three BMC fields so an unplaced asset is findable by its
#' assigned OR detected address.
cops_inventory_unplaced_search <- function(q, limit = 20L, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  tryCatch(cops_inventory_rows_refresh(con = con), error = function(e) NULL)
  pat <- gsub("[%_\\\\]", "", tolower(trimws(q %||% "")))
  empty <- data.frame(hostname = character(0), bmc_ip = character(0),
                      agent_bmc_ip = character(0),
                      bmc_ip_assigned = character(0),
                      bmc_ip_source = character(0),
                      asset_id = character(0),
                      stringsAsFactors = FALSE)
  if (!nzchar(pat)) return(empty)
  like <- paste0("%", pat, "%")
  res <- tryCatch(DBI::dbGetQuery(con,
    paste0("SELECT i.hostname, COALESCE(i.bmc_ip,'') bmc_ip,",
           "       COALESCE(a.agent_bmc_ip,'') agent_bmc_ip,",
           "       COALESCE(a.bmc_ip_assigned,'') bmc_ip_assigned,",
           "       COALESCE(a.bmc_ip_source,'') bmc_ip_source,",
           "       COALESCE(a.asset_id, i.asset_id, '') asset_id",
           "  FROM inventory_rows i",
           "  LEFT JOIN assets a ON a.asset_id = i.asset_id",
           " WHERE COALESCE(i.rack,'') = ''",
           "   AND (lower(i.hostname) LIKE ?",
           "        OR lower(COALESCE(i.bmc_ip,'')) LIKE ?",
           "        OR lower(COALESCE(a.agent_bmc_ip,'')) LIKE ?",
           "        OR lower(COALESCE(a.bmc_ip_assigned,'')) LIKE ?)",
           " ORDER BY i.hostname LIMIT ?"),
    params = list(like, like, like, like, as.integer(limit))),
    error = function(e) NULL)
  if (is.null(res)) empty else res
}
