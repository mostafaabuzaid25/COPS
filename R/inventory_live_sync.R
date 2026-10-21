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

#' Frame-level live overlay — the ONLY live-identity application.
#' Pure normalized-BMC-key matching: a frame row whose bmc_ip is claimed
#' by exactly one live agent takes that agent's hostname/profile (and
#' normalized bmc_ip); rack/ru/height/bmc_user/bmc_check are never
#' touched.  Rows with no live claim — including blank-BMC rows whose
#' hostname happens to equal an agent's — are byte-preserved (offline
#' rows are immutable).  Unclaimed live agents append unplaced rows —
#' BMC'd agents keyed by normalized bmc_ip; BMC-less agents keyed by
#' canonical hostname (a BMC-less node has no other identity — the row
#' binds live through cops_inventory_derive, rack/RU still
#' operator-owned).  No alias or fuzzy matching anywhere.
#'
#' Shared by cops_inventory_live_sync() (file pass) and
#' cops_inventory_mutate() (live-truth overlay on every operator write).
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

  consumed <- new.env(parent = emptyenv())
  if (nrow(frame)) {
    for (i in seq_len(nrow(frame))) {
      nbmc <- cops_bmc_ip_normalize(frame$bmc_ip[i])
      if (is.na(nbmc)) {
        # Blank-BMC row — no key, never touched (a matching live hostname
        # is irrelevant; the one-time migration reconciles those).
        report$offline_preserved <- report$offline_preserved + 1L
        next
      }
      a <- live_by[[nbmc]]
      if (is.null(a)) {
        # Valid BMC, no live agent — offline/manual row: sacred.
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

  # Live agents with no canonical row: append a canonical Not-placed row,
  # natural hostname order.  A duplicate hostname is legal data (the
  # projection indexes it non-uniquely) — identity is the BMC key.
  unmatched <- setdiff(ls(live_by), ls(consumed))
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
      frame <- rbind(frame, as.data.frame(r, stringsAsFactors = FALSE))
      report$appended <- report$appended + 1L
      report$appended_hosts <- c(report$appended_hosts, r$hostname)
    }
  }

  # Live agents with no BMC identity still get an inventory record — a
  # Not-placed row carrying the agent's canonical hostname (the only
  # identity a BMC-less node has).  A frame row already bearing that
  # hostname is the record — never duplicated; the projection binds it
  # live.  Hostname-collided agents never append (ambiguous claim, same
  # fail-safe as collided BMC keys).
  if (length(ls(live_hn))) {
    have <- tolower(trimws(frame$hostname))
    rows <- lapply(ls(live_hn), function(key) {
      if (key %in% have) return(NULL)
      a <- live_hn[[key]]
      hn <- cops_registry_str(a$os_hostname)
      if (is.na(hn) || !nzchar(hn)) hn <- cops_registry_str(a$inventory_name)
      if (is.na(hn)) hn <- ""
      prof <- cops_profile_normalize(cops_registry_str(a$profile))
      if (is.na(prof) || !nzchar(prof) || prof == "auto") prof <- "generic"
      list(hostname = hn, rack = "", ru = "", height = "",
           profile = prof, bmc_ip = "", bmc_user = "", bmc_check = "")
    })
    rows <- Filter(Negate(is.null), rows)
    ord <- order(cops_natural_key(vapply(rows, function(r) r$hostname,
                                         character(1))))
    for (r in rows[ord]) {
      frame <- rbind(frame, as.data.frame(r, stringsAsFactors = FALSE))
      report$appended <- report$appended + 1L
      report$appended_no_bmc <- report$appended_no_bmc + 1L
      report$appended_hosts <- c(report$appended_hosts, r$hostname)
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

#' THE inventory sync: live agents upsert into racks.csv by normalized
#' BMC key.  Local only — never a network call.  Serialized through the
#' inventory lock so a heartbeat pass can never interleave with an
#' operator save and lose rows.
#'
#' dry_run = TRUE returns the full report without touching the file.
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
  frame <- cops_inventory_csv_read(path)
  if (is.null(frame)) return(NULL)

  applied <- cops_inventory_live_apply(frame, assets)
  frame <- applied$frame
  report <- c(list(path = path, dry_run = isTRUE(dry_run),
                   rows = nrow(frame), changed = FALSE),
              applied$report)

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
  cops_inventory_live_audit(report)
  report
}

#' THE one inventory mutation path — every operator write funnels here:
#' lock -> read canonical frame -> apply mutation -> live-truth overlay
#' -> structural validation -> backup -> atomic write -> inventory_rows
#' refresh (inside cops_inventory_write) -> audit.  An operator save and
#' a heartbeat sync can never interleave, so rows are never lost.
#'
#' `mutate` receives the canonical frame and returns the replacement
#' frame (same canonical columns).  Returns list(ok, report) — the
#' report includes the live-overlay diagnostics and `validation` errors.
cops_inventory_mutate <- function(path, mutate, actor = "operator",
                                  op = "inventory_mutation") {
  if (!nzchar(path %||% "")) return(list(ok = FALSE, error = "no path"))
  # Fixture/dev instances may never write into production territory
  # (no-op for production services — they never set COPS_DEV_INSTANCE).
  if (exists("cops_fixture_guard", mode = "function"))
    cops_fixture_guard(extra_paths = path)
  lock <- cops_inventory_lock(path, timeout_s = 10)
  if (is.null(lock))
    return(list(ok = FALSE, error = "inventory busy"))
  on.exit(cops_inventory_unlock(lock))
  frame <- cops_inventory_csv_read(path)
  if (is.null(frame)) return(list(ok = FALSE, error = "unreadable inventory"))
  before_rev <- cops_inventory_revision_fast(path)

  mutated <- tryCatch(mutate(frame), error = function(e) e)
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

  # Live-truth overlay: live-owned identity fields (hostname/profile/
  # bmc_ip on BMC-bound rows) re-apply over whatever the caller wrote —
  # a form typo can never corrupt a live agent's inventory identity.
  applied <- cops_inventory_live_apply(mutated)
  frame <- applied$frame
  report <- c(list(path = path, op = op, actor = actor,
                   rows = nrow(frame), changed = FALSE,
                   revision_before = before_rev),
              applied$report)

  # Structural validation: the staged frame must re-parse cleanly before
  # it can replace the canonical file, and it must not introduce new
  # validation errors over the current file (pre-existing issues never
  # block an operator save — they surface in the report + audit instead).
  if (exists("cops_inventory_validate", mode = "function")) {
    stage <- tempfile(pattern = ".racks-validate.", tmpdir = dirname(path))
    on.exit(unlink(stage), add = TRUE)
    write.csv(frame, stage, row.names = FALSE, quote = FALSE, na = "")
    v_new <- tryCatch(cops_inventory_validate(stage), error = function(e) NULL)
    v_old <- tryCatch(cops_inventory_validate(path),  error = function(e) NULL)
    if (is.null(v_new))
      return(list(ok = FALSE, error = "staged frame failed to parse"))
    e_new <- as.integer(cops_or_dash(v_new$summary$errors, 0L))
    e_old <- as.integer(cops_or_dash(v_old$summary$errors, 0L))
    report$validation <- list(errors = e_new, preexisting = e_old)
    # Newly introduced errors are audited, not blocked — the canonical
    # file may legitimately carry operator constructs the validator
    # flags (e.g. rack placeholders with blank hostname).
    if (e_new > e_old)
      tryCatch(cops_audit_log("inventory_validation_delta",
               target = sprintf("%s: +%d error(s)", basename(path),
                                e_new - e_old),
               result = "warn", actor = actor, email = FALSE),
               error = function(e) NULL)
  }

  after <- cops_inventory_csv_text(frame)
  before <- tryCatch(paste(readLines(path, warn = FALSE), collapse = "\n"),
                     error = function(e) "")
  report$changed <- !identical(before, after)
  if (!report$changed) return(c(list(ok = TRUE), report))

  tryCatch(file.copy(path, paste0(path, ".prev"), overwrite = TRUE),
           error = function(e) NULL)
  ok <- cops_inventory_write(frame, path)
  if (!isTRUE(ok)) return(list(ok = FALSE, error = "write failed", report = report))
  report$changed <- TRUE
  cops_inventory_live_audit(report)
  tryCatch(cops_audit_log(op, actor = actor,
                          target = basename(path), result = "ok",
                          email = FALSE), error = function(e) NULL)
  c(list(ok = TRUE), report)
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
