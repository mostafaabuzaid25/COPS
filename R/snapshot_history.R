# =============================================================================
# snapshot_history.R — durable COPS snapshot history and restore points
# =============================================================================
#
# The history store has two deliberately separate tiers:
#   * node_history records changed operational metrics (plus a heartbeat) for
#     fast node-level charts without duplicating the whole fleet every cycle;
#   * snapshot_records keeps small metadata for each unique semantic collection
#     within a restore interval and a bounded set of compressed JSON points.
#
# Restoring a record replaces only the COPS merged observation file. It never
# runs a command on a node, changes Slurm, or sends a BMC power operation.

# Time Machine tunables resolve in this order:
#   1. COPS_SNAPSHOT_* environment variable (ops override, always wins)
#   2. The settings JSON written from Config > Time Machine
#   3. The built-in default
cops_snapshot_settings_path <- function() {
  configured <- Sys.getenv("COPS_SNAPSHOT_SETTINGS", "")
  if (nzchar(configured)) return(configured)
  ops_dir <- "/etc/cops-hpc-ops"
  if (exists("cops_site", mode = "function")) {
    coll <- suppressWarnings(as.character(
      tryCatch(cops_site()$collection_dir, error = function(e) "")))[1L]
    if (!is.na(coll) && nzchar(coll)) ops_dir <- dirname(coll)
  }
  file.path(ops_dir, "time-machine.json")
}

cops_snapshot_settings <- function() {
  path <- cops_snapshot_settings_path()
  if (!file.exists(path)) return(list())
  value <- tryCatch(jsonlite::fromJSON(path, simplifyVector = TRUE),
                    error = function(e) NULL)
  if (is.list(value)) value else list()
}

cops_snapshot_save_settings <- function(settings) {
  path <- cops_snapshot_settings_path()
  dir <- dirname(path)
  if (!dir.exists(dir)) dir.create(dir, recursive = TRUE, mode = "0700")
  tmp <- tempfile(".cops-tm-cfg-", tmpdir = dir, fileext = ".json")
  on.exit(if (file.exists(tmp)) unlink(tmp), add = TRUE)
  jsonlite::write_json(settings, tmp, auto_unbox = TRUE, pretty = TRUE)
  tryCatch(Sys.chmod(tmp, "0600"), error = function(e) NULL)
  if (!file.rename(tmp, path)) stop("Could not publish the Time Machine settings file")
  invisible(path)
}

cops_snapshot_env_int <- function(name, default, minimum = 1L, settings_key = NULL) {
  raw <- Sys.getenv(name, "")
  if (nzchar(raw)) {
    value <- suppressWarnings(as.integer(raw))
    return(if (is.na(value) || value < minimum) as.integer(default) else value)
  }
  if (!is.null(settings_key)) {
    value <- suppressWarnings(as.integer(cops_snapshot_settings()[[settings_key]]))
    if (length(value) == 1L && !is.na(value) && value >= minimum) return(value)
  }
  as.integer(default)
}

# Effective values plus where each came from, for Config > Time Machine.
cops_snapshot_effective_settings <- function() {
  settings <- cops_snapshot_settings()
  src <- function(env, key) {
    if (nzchar(Sys.getenv(env, ""))) return("environment")
    if (!is.null(settings[[key]])) return("settings file")
    "default"
  }
  list(
    history_days = cops_snapshot_env_int("COPS_SNAPSHOT_HISTORY_DAYS", 30L,
                                         settings_key = "history_days"),
    restore_days = cops_snapshot_env_int("COPS_SNAPSHOT_RESTORE_DAYS", 7L,
                                         settings_key = "restore_days"),
    restore_interval_s = cops_snapshot_env_int("COPS_SNAPSHOT_RESTORE_INTERVAL", 3600L,
                                               minimum = 60L, settings_key = "restore_interval_s"),
    heartbeat_s = cops_snapshot_env_int("COPS_SNAPSHOT_HEARTBEAT", 300L,
                                        minimum = 30L, settings_key = "heartbeat_s"),
    max_metric_rows = cops_snapshot_env_int("COPS_SNAPSHOT_MAX_METRIC_ROWS", 2000000L,
                                            settings_key = "max_metric_rows"),
    max_payload_bytes = cops_snapshot_env_int("COPS_SNAPSHOT_MAX_PAYLOAD_BYTES", 0L,
                                              minimum = 0L, settings_key = "max_payload_bytes"),
    prune_batch = cops_snapshot_env_int("COPS_SNAPSHOT_PRUNE_BATCH", 5000L,
                                        settings_key = "prune_batch"),
    history_days_src = src("COPS_SNAPSHOT_HISTORY_DAYS", "history_days"),
    restore_days_src = src("COPS_SNAPSHOT_RESTORE_DAYS", "restore_days"),
    restore_interval_s_src = src("COPS_SNAPSHOT_RESTORE_INTERVAL", "restore_interval_s"),
    heartbeat_s_src = src("COPS_SNAPSHOT_HEARTBEAT", "heartbeat_s"),
    max_metric_rows_src = src("COPS_SNAPSHOT_MAX_METRIC_ROWS", "max_metric_rows"),
    max_payload_bytes_src = src("COPS_SNAPSHOT_MAX_PAYLOAD_BYTES", "max_payload_bytes"),
    prune_batch_src = src("COPS_SNAPSHOT_PRUNE_BATCH", "prune_batch"),
    settings_path = cops_snapshot_settings_path(),
    db_path = cops_snapshot_db_path(),
    time_machine_dir = cops_snapshot_time_machine_dir()
  )
}

cops_snapshot_db_path <- function() {
  configured <- Sys.getenv("COPS_SNAPSHOT_DB", "")
  if (nzchar(configured)) return(configured)
  site <- if (exists("cops_site")) cops_site() else list()
  base <- if (!is.null(site$lib_dir) && nzchar(as.character(site$lib_dir[1L]))) {
    as.character(site$lib_dir[1L])
  } else "/var/lib/cops"
  file.path(base, if (identical(Sys.getenv("COPS_ENV"), "development"))
    "snapshot-history-dev.sqlite" else "snapshot-history.sqlite")
}

cops_snapshot_time_machine_dir <- function() {
  configured <- Sys.getenv("COPS_SNAPSHOT_TIME_MACHINE_DIR", "")
  if (nzchar(configured)) return(configured)
  file.path(dirname(cops_snapshot_db_path()), "time-machine")
}

cops_snapshot_time_machine_state_path <- function() {
  file.path(cops_snapshot_time_machine_dir(), "active.json")
}

cops_snapshot_time_machine_state <- function() {
  path <- cops_snapshot_time_machine_state_path()
  if (!file.exists(path)) return(NULL)
  state <- tryCatch(jsonlite::fromJSON(path, simplifyVector = TRUE), error = function(e) NULL)
  if (is.null(state) || !isTRUE(state$active) || is.null(state$snapshot_path) ||
      !file.exists(state$snapshot_path)) return(NULL)
  state
}

cops_snapshot_return_live <- function() {
  state <- cops_snapshot_time_machine_state()
  state_path <- cops_snapshot_time_machine_state_path()
  snapshot_path <- if (!is.null(state)) as.character(state$snapshot_path[1L]) else
    file.path(cops_snapshot_time_machine_dir(), "restored-snapshot.json")
  allowed_dir <- normalizePath(cops_snapshot_time_machine_dir(), mustWork = FALSE)
  candidate <- normalizePath(snapshot_path, mustWork = FALSE)
  if (startsWith(candidate, paste0(allowed_dir, .Platform$file.sep)) && file.exists(candidate)) {
    unlink(candidate, force = TRUE)
  }
  if (file.exists(state_path)) unlink(state_path, force = TRUE)
  if (exists("COPS_CACHE_LAST", inherits = TRUE)) {
    COPS_CACHE_LAST$path <<- NULL
    COPS_CACHE_LAST$mtime <<- NULL
    COPS_CACHE_LAST$size <<- NULL
    COPS_CACHE_LAST$data <<- NULL
  }
  invisible(TRUE)
}

cops_snapshot_db <- function(path = cops_snapshot_db_path()) {
  if (!requireNamespace("DBI", quietly = TRUE) ||
      !requireNamespace("RSQLite", quietly = TRUE)) {
    stop("DBI and RSQLite are required for snapshot history")
  }
  parent <- dirname(path)
  if (!dir.exists(parent)) dir.create(parent, recursive = TRUE, mode = "0700")
  con <- cops_sqlite_open(path, foreign_keys = TRUE)
  if (Sys.info()["sysname"] == "Linux") tryCatch(Sys.chmod(path, "0600"), error = function(e) NULL)
  con
}

cops_snapshot_init <- function(con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  # Fast path: the last schema table marks a fully-initialized store — the
  # CREATE sweep below is one-time init, not per-request upkeep.  The
  # sentinel is the newest table so existing databases re-run the
  # (all IF NOT EXISTS) sweep when the schema grows.
  tables <- tryCatch(DBI::dbGetQuery(con,
    "SELECT name FROM sqlite_master WHERE type='table'")$name,
    error = function(e) character(0))
  # Idempotent index upgrades — applied on every init so existing stores
  # (which skip the one-time CREATE sweep below) still gain new indexes.
  # idx_snapshot_recorded backs the snapshot_records ORDER BY recorded_at
  # sort in cops_snapshot_list(); idx_node_history_lower_node is an SQLite
  # expression index matching the lower(node) predicate used by
  # cops_snapshot_node_history() without changing stored data.
  index_upgrades <- c(
    "CREATE INDEX IF NOT EXISTS idx_snapshot_recorded ON snapshot_records(recorded_at DESC)",
    "CREATE INDEX IF NOT EXISTS idx_node_history_lower_node ON node_history(lower(node))"
  )
  if ("infra_latest" %in% tables) {
    for (sql in index_upgrades) DBI::dbExecute(con, sql)
    return(invisible(TRUE))
  }
  # INCREMENTAL auto_vacuum only takes effect on databases created after the
  # pragma is set — retrofitting an existing store requires a manual VACUUM
  # and stays an operator step.  With it, per-prune incremental_vacuum
  # trickles freed pages back to the OS.
  DBI::dbExecute(con, "PRAGMA auto_vacuum = INCREMENTAL")
  statements <- c(
    "CREATE TABLE IF NOT EXISTS snapshot_records (
       snapshot_id TEXT PRIMARY KEY,
       captured_at TEXT NOT NULL,
       captured_epoch INTEGER NOT NULL,
       recorded_at TEXT NOT NULL,
       source_path TEXT,
       reason TEXT,
       node_count INTEGER NOT NULL DEFAULT 0,
       restorable INTEGER NOT NULL DEFAULT 0,
       payload_encoding TEXT,
       payload_blob BLOB,
       raw_bytes INTEGER,
       compressed_bytes INTEGER,
       restored_count INTEGER NOT NULL DEFAULT 0,
       last_restored_at TEXT
     )",
    "CREATE INDEX IF NOT EXISTS idx_snapshot_captured ON snapshot_records(captured_epoch DESC)",
    "CREATE INDEX IF NOT EXISTS idx_snapshot_restorable ON snapshot_records(restorable, captured_epoch DESC)",
    "CREATE TABLE IF NOT EXISTS node_history (
       history_id INTEGER PRIMARY KEY AUTOINCREMENT,
       snapshot_id TEXT NOT NULL,
       node TEXT NOT NULL,
       observed_at TEXT NOT NULL,
       observed_epoch INTEGER NOT NULL,
       health TEXT,
       slurm_state TEXT,
       power_state TEXT,
       ssh_status TEXT,
       cpu_pct REAL,
       memory_pct REAL,
       load_1 REAL,
       power_w REAL,
       inlet_temp_c REAL,
       cpu_temp_c REAL,
       gpu_util_pct REAL,
       gpu_temp_c REAL,
       gpu_power_w REAL,
       active_jobs INTEGER,
       cpu_allocated REAL,
       cpu_total REAL,
       memory_allocated_mb REAL,
       memory_total_mb REAL,
       metric_hash TEXT NOT NULL,
       FOREIGN KEY(snapshot_id) REFERENCES snapshot_records(snapshot_id) ON DELETE CASCADE
     )",
    "CREATE INDEX IF NOT EXISTS idx_node_history_node_time ON node_history(node, observed_epoch DESC)",
    "CREATE TABLE IF NOT EXISTS node_latest (
       node TEXT PRIMARY KEY,
       metric_hash TEXT NOT NULL,
       observed_epoch INTEGER NOT NULL,
       history_id INTEGER
     )",
    # Infrastructure (SNMP) devices get their own trend tables — never the
    # server node_history columns.  Metrics map from the normalized profile
    # names (power.output_watts, electrical.current_amps, …) so every SNMP
    # profile lands in the same generic shape.
    "CREATE TABLE IF NOT EXISTS infra_history (
       history_id INTEGER PRIMARY KEY AUTOINCREMENT,
       snapshot_id TEXT NOT NULL,
       asset TEXT NOT NULL,
       device_class TEXT,
       observed_at TEXT NOT NULL,
       observed_epoch INTEGER NOT NULL,
       quality TEXT,
       health_status TEXT,
       power_w REAL,
       input_w REAL,
       current_a REAL,
       voltage_v REAL,
       apparent_va REAL,
       power_factor REAL,
       temp_c REAL,
       humidity_pct REAL,
       capacity_pct REAL,
       energy_kwh REAL,
       collector TEXT,
       metric_hash TEXT NOT NULL,
       FOREIGN KEY(snapshot_id) REFERENCES snapshot_records(snapshot_id) ON DELETE CASCADE
     )",
    "CREATE INDEX IF NOT EXISTS idx_infra_history_asset_time ON infra_history(asset, observed_epoch DESC)",
    "CREATE TABLE IF NOT EXISTS infra_latest (
       asset TEXT PRIMARY KEY,
       metric_hash TEXT NOT NULL,
       observed_epoch INTEGER NOT NULL,
       history_id INTEGER
     )",
    index_upgrades
  )
  for (sql in statements) DBI::dbExecute(con, sql)
  invisible(TRUE)
}

cops_snapshot_scalar <- function(value, default = NA_character_) {
  if (is.null(value) || !length(value)) return(default)
  value <- value[[1L]]
  if (is.null(value) || is.na(value)) return(default)
  as.character(value)
}

cops_snapshot_number <- function(value) {
  if (is.list(value)) {
    # Metric envelopes may legitimately contain `value: null` or only a
    # collection status. Those are missing observations, not numeric values.
    if (!"value" %in% names(value) || is.null(value$value)) return(NA_real_)
    value <- value$value
  }
  if (is.null(value) || !length(value) || is.list(value)) return(NA_real_)
  result <- suppressWarnings(as.numeric(value[[1L]]))
  if (length(result) != 1L || !is.finite(result)) NA_real_ else result
}

cops_snapshot_epoch <- function(value, fallback = Sys.time()) {
  text <- cops_snapshot_scalar(value, "")
  parsed <- suppressWarnings(as.POSIXct(text, tz = "UTC", tryFormats = c(
    "%Y-%m-%dT%H:%M:%OSZ", "%Y-%m-%dT%H:%M:%OS%z", "%Y-%m-%d %H:%M:%OS"
  )))
  if (is.na(parsed)) parsed <- as.POSIXct(fallback, tz = "UTC")
  as.integer(parsed)
}

cops_snapshot_normalize_envelope <- function(envelope) {
  if (isTRUE(envelope$ok)) return(envelope$data)
  if (is.list(envelope$nodes)) return(list(
    nodes = envelope$nodes,
    meta = if (is.list(envelope$meta)) envelope$meta else list(),
    generated_at = envelope$generated_at
  ))
  NULL
}

cops_snapshot_parse_raw <- function(bytes) {
  envelope <- jsonlite::fromJSON(rawToChar(bytes), simplifyVector = FALSE,
    simplifyDataFrame = FALSE, simplifyMatrix = FALSE)
  data <- cops_snapshot_normalize_envelope(envelope)
  if (is.null(data) || !is.list(data$nodes)) stop("Snapshot payload has no node map")
  data
}

# A collection refresh updates generated_at/collected_at throughout the merged
# document even when no operational fact changed.  Hashing the raw JSON made
# every such poll a new snapshot_record and steadily grew SQLite metadata.
# Remove only collector bookkeeping timestamps (not event timestamps such as
# triggered_at/observed_at).  Scrubbing the already-validated JSON is much less
# expensive than recursively copying and re-serializing a 500+ node document.
# The negative lookbehind avoids treating JSON-looking text inside an escaped
# command-output string as an object member.
cops_snapshot_semantic_id <- function(raw_bytes) {
  text <- rawToChar(raw_bytes)
  timestamp_member <- paste0(
    '(?<!\\\\)("(?:generated_at|collected_at)"[[:space:]]*:[[:space:]]*)',
    '"(?:\\\\.|[^"\\\\])*"'
  )
  semantic <- gsub(timestamp_member, '\\1""', text, perl = TRUE)
  paste0("sv2_", digest::digest(semantic, algo = "xxhash64", serialize = FALSE))
}

cops_snapshot_node_row <- function(node, key, snapshot_id, observed_at, observed_epoch) {
  slurm <- if (is.list(node$slurm)) node$slurm else list()
  bmc <- if (is.list(node$bmc)) node$bmc else list()
  os <- if (is.list(node$os)) node$os else list()
  gpu <- if (is.list(node$gpu)) node$gpu else list()
  health <- if (is.list(node$health)) node$health else list()

  gpu_util <- cops_snapshot_number(gpu$utilization_pct)
  gpu_temp <- cops_snapshot_number(gpu$temperature_max_c)
  gpu_power <- cops_snapshot_number(gpu$power_total_w)
  # Some collectors expose only per-device GPU values. Aggregate those when
  # the already-normalized summary is absent.
  devices <- if (is.list(gpu$devices)) gpu$devices else list()
  if (length(devices)) {
    dev_num <- function(field) {
      vals <- vapply(devices, function(device) cops_snapshot_number(device[[field]]), numeric(1))
      vals[is.finite(vals)]
    }
    if (!is.finite(gpu_util)) { vals <- dev_num("utilization_pct"); if (length(vals)) gpu_util <- mean(vals) }
    if (!is.finite(gpu_temp)) { vals <- dev_num("temperature_c"); if (length(vals)) gpu_temp <- max(vals) }
    if (!is.finite(gpu_power)) { vals <- dev_num("power_w"); if (length(vals)) gpu_power <- sum(vals) }
  }

  values <- list(
    health = cops_snapshot_scalar(health$state, "UNKNOWN"),
    slurm_state = cops_snapshot_scalar(slurm$state, "UNKNOWN"),
    power_state = cops_snapshot_scalar(bmc$power_state, cops_snapshot_scalar(node$power, "unknown")),
    ssh_status = cops_snapshot_scalar(node$ssh$status, "unknown"),
    cpu_pct = cops_snapshot_number(os$cpu_pct),
    memory_pct = cops_snapshot_number(os$memory_pct),
    load_1 = cops_snapshot_number(os$load_1),
    power_w = cops_snapshot_number(bmc$power_w),
    inlet_temp_c = cops_snapshot_number(bmc$inlet_temp_c),
    cpu_temp_c = cops_snapshot_number(bmc$cpu_temp_max_c),
    gpu_util_pct = gpu_util,
    gpu_temp_c = gpu_temp,
    gpu_power_w = gpu_power,
    active_jobs = cops_snapshot_number(slurm$active_jobs),
    cpu_allocated = cops_snapshot_number(slurm$cpu_allocated),
    cpu_total = cops_snapshot_number(slurm$cpu_total),
    memory_allocated_mb = cops_snapshot_number(slurm$memory_allocated_mb),
    memory_total_mb = cops_snapshot_number(slurm$memory_total_mb)
  )
  signature <- paste(vapply(values, function(value) {
    if (!length(value) || is.na(value[[1L]])) "NA" else as.character(value[[1L]])
  }, character(1)), collapse = "|")
  data.frame(
    snapshot_id = snapshot_id,
    node = cops_snapshot_scalar(node$node, key),
    observed_at = observed_at,
    observed_epoch = as.integer(observed_epoch),
    health = values$health,
    slurm_state = values$slurm_state,
    power_state = values$power_state,
    ssh_status = values$ssh_status,
    cpu_pct = values$cpu_pct,
    memory_pct = values$memory_pct,
    load_1 = values$load_1,
    power_w = values$power_w,
    inlet_temp_c = values$inlet_temp_c,
    cpu_temp_c = values$cpu_temp_c,
    gpu_util_pct = values$gpu_util_pct,
    gpu_temp_c = values$gpu_temp_c,
    gpu_power_w = values$gpu_power_w,
    active_jobs = values$active_jobs,
    cpu_allocated = values$cpu_allocated,
    cpu_total = values$cpu_total,
    memory_allocated_mb = values$memory_allocated_mb,
    memory_total_mb = values$memory_total_mb,
    metric_hash = digest::digest(signature, algo = "xxhash64", serialize = FALSE),
    stringsAsFactors = FALSE
  )
}

# One merged `infrastructure` record -> one infra_history row.  `metrics` is
# the normalized map from cops_snmp_snapshot(); each entry may be a scalar or
# a {value, quality, unit, …} envelope — cops_snapshot_number() reads both.
cops_snapshot_infra_row <- function(infra, key, snapshot_id, observed_at,
                                    observed_epoch) {
  metrics <- if (is.list(infra$metrics)) infra$metrics else list()
  mnum <- function(name) {
    rec <- metrics[[name]]
    if (is.null(rec)) return(NA_real_)
    cops_snapshot_number(if (is.list(rec)) rec$value else rec)
  }
  mtext <- function(name, default = NA_character_) {
    rec <- metrics[[name]]
    if (is.null(rec)) return(default)
    cops_snapshot_scalar(if (is.list(rec)) rec$value else rec, default)
  }
  values <- list(
    quality = cops_snapshot_scalar(infra$quality, "unavailable"),
    health_status = mtext("health.status", "UNKNOWN"),
    power_w = mnum("power.output_watts"),
    input_w = mnum("power.input_watts"),
    current_a = mnum("electrical.current_amps"),
    voltage_v = mnum("electrical.voltage_volts"),
    apparent_va = mnum("electrical.apparent_power_va"),
    power_factor = mnum("electrical.power_factor"),
    temp_c = mnum("temperature.celsius"),
    humidity_pct = mnum("humidity.percent"),
    capacity_pct = mnum("power.capacity_used_pct"),
    energy_kwh = mnum("energy.kwh")
  )
  signature <- paste(vapply(values, function(value) {
    if (!length(value) || is.na(value[[1L]])) "NA" else as.character(value[[1L]])
  }, character(1)), collapse = "|")
  data.frame(
    snapshot_id = snapshot_id,
    asset = cops_snapshot_scalar(infra$asset_id, key),
    device_class = cops_snapshot_scalar(infra$device_class, "other_snmp"),
    observed_at = observed_at,
    observed_epoch = as.integer(observed_epoch),
    quality = values$quality,
    health_status = values$health_status,
    power_w = values$power_w,
    input_w = values$input_w,
    current_a = values$current_a,
    voltage_v = values$voltage_v,
    apparent_va = values$apparent_va,
    power_factor = values$power_factor,
    temp_c = values$temp_c,
    humidity_pct = values$humidity_pct,
    capacity_pct = values$capacity_pct,
    energy_kwh = values$energy_kwh,
    collector = cops_snapshot_scalar(infra$collector, "cops-snmp"),
    metric_hash = digest::digest(signature, algo = "xxhash64", serialize = FALSE),
    stringsAsFactors = FALSE
  )
}

#' Bounded retention: payloads age out of the restore window, expired records
#' and orphaned/dangling rows are deleted in fixed-size batches — never one
#' unbounded DELETE, never a full VACUUM during active operation (mirrors
#' cops_jobs_retention in R/jobs/engine.R).
cops_snapshot_prune <- function(con = NULL, now_epoch = as.integer(Sys.time())) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  history_days <- cops_snapshot_env_int("COPS_SNAPSHOT_HISTORY_DAYS", 30L,
                                        settings_key = "history_days")
  restore_days <- cops_snapshot_env_int("COPS_SNAPSHOT_RESTORE_DAYS", 7L,
                                        settings_key = "restore_days")
  max_metric_rows <- cops_snapshot_env_int("COPS_SNAPSHOT_MAX_METRIC_ROWS", 2000000L,
                                           settings_key = "max_metric_rows")
  # 0 = unlimited: existing deployments keep age-only payload retention.
  max_payload_bytes <- cops_snapshot_env_int("COPS_SNAPSHOT_MAX_PAYLOAD_BYTES", 0L,
                                             minimum = 0L,
                                             settings_key = "max_payload_bytes")
  batch <- cops_snapshot_env_int("COPS_SNAPSHOT_PRUNE_BATCH", 5000L,
                                 settings_key = "prune_batch")
  history_cutoff <- now_epoch - history_days * 86400L
  restore_cutoff <- now_epoch - restore_days * 86400L
  # Demote payloads that left the restore window (keeps the metadata row).
  DBI::dbExecute(con, paste(
    "UPDATE snapshot_records SET restorable=0, payload_encoding=NULL,",
    "payload_blob=NULL, compressed_bytes=NULL WHERE restorable=1 AND captured_epoch < ?"
  ), params = list(restore_cutoff))
  batched <- function(sql, params = NULL) {
    repeat {
      n <- tryCatch(
        DBI::dbExecute(con, sprintf(sql, batch), params = params),
        error = function(e) -1L)
      if (!isTRUE(n > 0L)) break
      if (n < batch) break
    }
    invisible(TRUE)
  }
  # Expired snapshot metadata.
  batched(
    "DELETE FROM snapshot_records WHERE snapshot_id IN (
       SELECT snapshot_id FROM snapshot_records WHERE captured_epoch < ? LIMIT %d)",
    params = list(history_cutoff))
  # Orphaned metric rows — the FK cascade only fires on connections opened
  # with foreign_keys=ON, so sweep explicitly on every connection.
  batched(
    "DELETE FROM node_history WHERE history_id IN (
       SELECT history_id FROM node_history
       WHERE snapshot_id NOT IN (SELECT snapshot_id FROM snapshot_records)
       LIMIT %d)")
  batched(
    "DELETE FROM infra_history WHERE history_id IN (
       SELECT history_id FROM infra_history
       WHERE snapshot_id NOT IN (SELECT snapshot_id FROM snapshot_records)
       LIMIT %d)")
  # Row caps: drop the oldest metric rows once a table exceeds the cap.
  for (table in c("node_history", "infra_history")) {
    total <- DBI::dbGetQuery(con, sprintf("SELECT COUNT(*) AS n FROM %s", table))$n[1L]
    excess <- as.integer(total) - max_metric_rows
    while (excess > 0L) {
      n <- tryCatch(DBI::dbExecute(con, sprintf(
        "DELETE FROM %s WHERE history_id IN (
           SELECT history_id FROM %s ORDER BY observed_epoch ASC, history_id ASC
           LIMIT %d)", table, table, min(excess, batch))),
        error = function(e) -1L)
      if (!isTRUE(n > 0L)) break
      excess <- excess - n
    }
  }
  # Latest-pointer tables: drop rows whose node/asset vanished entirely or
  # whose history_id target was pruned — the next record cycle repopulates.
  batched(
    "DELETE FROM node_latest WHERE node IN (
       SELECT node FROM node_latest
       WHERE node NOT IN (SELECT node FROM node_history GROUP BY node)
          OR history_id IS NULL
          OR history_id NOT IN (SELECT history_id FROM node_history)
       LIMIT %d)")
  batched(
    "DELETE FROM infra_latest WHERE asset IN (
       SELECT asset FROM infra_latest
       WHERE asset NOT IN (SELECT asset FROM infra_history GROUP BY asset)
          OR history_id IS NULL
          OR history_id NOT IN (SELECT history_id FROM infra_history)
       LIMIT %d)")
  # Byte cap: demote the oldest restorable payloads until the stored blob
  # total fits.  pre_restore:* backups are emergency rollback points and are
  # exempt — they must survive to serve cops_snapshot_restore().
  if (max_payload_bytes > 0L) {
    repeat {
      total <- DBI::dbGetQuery(con, paste(
        "SELECT COALESCE(SUM(compressed_bytes),0) AS n FROM snapshot_records",
        "WHERE restorable=1"))$n[1L]
      if (is.na(total) || total <= max_payload_bytes) break
      n <- tryCatch(DBI::dbExecute(con, sprintf(paste(
        "UPDATE snapshot_records SET restorable=0, payload_encoding=NULL,",
        "payload_blob=NULL, compressed_bytes=NULL WHERE snapshot_id IN (",
        "  SELECT snapshot_id FROM snapshot_records",
        "  WHERE restorable=1 AND (reason IS NULL OR reason NOT LIKE 'pre_restore:%%')",
        "  ORDER BY captured_epoch ASC, snapshot_id ASC LIMIT %d)"), batch)),
        error = function(e) -1L)
      if (!isTRUE(n > 0L)) break
    }
  }
  # Bounded page reclaim — trickles freed pages back to the OS when the DB
  # was created with auto_vacuum=INCREMENTAL; a no-op otherwise.  Never a
  # full VACUUM.
  tryCatch(DBI::dbExecute(con, "PRAGMA incremental_vacuum(256)"),
           error = function(e) NULL)
  invisible(TRUE)
}

cops_snapshot_record <- function(data, raw_bytes, source_path = "", reason = "collection",
                                 force_payload = FALSE, con = NULL) {
  if (is.null(data) || !is.list(data$nodes) || !length(raw_bytes)) {
    stop("Cannot record an empty snapshot")
  }
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)

  generated <- cops_snapshot_scalar(data$generated_at,
    cops_snapshot_scalar(data$meta$completed_at, format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")))
  epoch <- cops_snapshot_epoch(generated)
  interval <- cops_snapshot_env_int("COPS_SNAPSHOT_RESTORE_INTERVAL", 3600L,
                                    minimum = 60L, settings_key = "restore_interval_s")
  # Bound semantic reuse to one restore interval.  This keeps long-running,
  # unchanged fleets eligible for retention pruning and periodic restore points
  # while collapsing timestamp-only polls inside the interval.
  cohort <- floor(epoch / interval)
  semantic_id <- cops_snapshot_semantic_id(raw_bytes)
  snapshot_id <- paste0("s2_", digest::digest(paste(semantic_id, cohort, sep = ":"),
                                               algo = "xxhash64", serialize = FALSE))
  observed_at <- format(as.POSIXct(epoch, origin = "1970-01-01", tz = "UTC"),
                        "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  recorded_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
  existing <- DBI::dbGetQuery(con,
    "SELECT snapshot_id, restorable FROM snapshot_records WHERE snapshot_id=?",
    params = list(snapshot_id))
  is_new <- nrow(existing) == 0L

  latest_payload <- DBI::dbGetQuery(con,
    "SELECT MAX(captured_epoch) AS epoch FROM snapshot_records WHERE restorable=1")$epoch[1L]
  make_payload <- isTRUE(force_payload) || is.na(latest_payload) ||
    (epoch - as.integer(latest_payload)) >= interval
  has_payload <- !is_new && isTRUE(existing$restorable[1L] == 1L)
  write_payload <- isTRUE(make_payload) && !has_payload
  compressed <- if (write_payload) memCompress(raw_bytes, type = "gzip") else raw(0)

  inserted_rows <- 0L
  DBI::dbWithTransaction(con, {
    if (is_new) {
      DBI::dbExecute(con, paste(
        "INSERT INTO snapshot_records",
        "(snapshot_id,captured_at,captured_epoch,recorded_at,source_path,reason,node_count,",
        " restorable,payload_encoding,payload_blob,raw_bytes,compressed_bytes)",
        "VALUES (?,?,?,?,?,?,?,?,?,?,?,?)"
      ), params = list(snapshot_id, observed_at, epoch, recorded_at, source_path,
        reason, length(data$nodes), as.integer(write_payload),
        if (write_payload) "gzip-json" else NA_character_,
        if (write_payload) list(compressed) else list(NULL),
        length(raw_bytes), if (write_payload) length(compressed) else NA_integer_))
    } else if (write_payload) {
      DBI::dbExecute(con, paste(
        "UPDATE snapshot_records SET restorable=1,payload_encoding='gzip-json',",
        "payload_blob=?,raw_bytes=?,compressed_bytes=?,reason=? WHERE snapshot_id=?"
      ), params = list(list(compressed), length(raw_bytes), length(compressed), reason, snapshot_id))
    }

    inserted <- 0L
    # Reused semantic IDs still participate in the node heartbeat.  This keeps
    # trend coverage without inserting a duplicate fleet-level metadata row.
    {
      latest <- DBI::dbGetQuery(con,
        "SELECT node, metric_hash, observed_epoch FROM node_latest")
      latest_map <- if (nrow(latest)) split(latest, latest$node) else list()
      heartbeat <- cops_snapshot_env_int("COPS_SNAPSHOT_HEARTBEAT", 300L,
                                         minimum = 30L, settings_key = "heartbeat_s")
      rows <- lapply(names(data$nodes), function(key) {
        row <- cops_snapshot_node_row(data$nodes[[key]], key, snapshot_id, observed_at, epoch)
        prior <- latest_map[[row$node[1L]]]
        changed <- is.null(prior) || !identical(prior$metric_hash[1L], row$metric_hash[1L]) ||
          (epoch - as.integer(prior$observed_epoch[1L])) >= heartbeat
        if (changed) row else NULL
      })
      rows <- Filter(Negate(is.null), rows)
      if (length(rows)) {
        frame <- do.call(rbind, rows)
        DBI::dbAppendTable(con, "node_history", frame)
        inserted <- nrow(frame)
        ids <- DBI::dbGetQuery(con, paste(
          "SELECT history_id,node,metric_hash,observed_epoch FROM node_history",
          "WHERE snapshot_id=? AND observed_epoch=? ORDER BY history_id DESC"
        ), params = list(snapshot_id, epoch))
        ids <- ids[!duplicated(ids$node), , drop = FALSE]
        sql <- paste(
          "INSERT INTO node_latest(node,metric_hash,observed_epoch,history_id) VALUES(?,?,?,?)",
          "ON CONFLICT(node) DO UPDATE SET metric_hash=excluded.metric_hash,",
          "observed_epoch=excluded.observed_epoch,history_id=excluded.history_id"
        )
        for (i in seq_len(nrow(ids))) DBI::dbExecute(con, sql, params = unname(as.list(ids[i, c(
          "node", "metric_hash", "observed_epoch", "history_id"
        )])))
      }
    }
    # Infrastructure devices trend in their own table with the same
    # change/heartbeat rule — never in node_history.
    if (is.list(data$infrastructure) && length(data$infrastructure)) {
      infra_latest <- DBI::dbGetQuery(con,
        "SELECT asset, metric_hash, observed_epoch FROM infra_latest")
      infra_latest_map <- if (nrow(infra_latest))
        split(infra_latest, infra_latest$asset) else list()
      heartbeat <- cops_snapshot_env_int("COPS_SNAPSHOT_HEARTBEAT", 300L,
                                         minimum = 30L, settings_key = "heartbeat_s")
      rows <- lapply(names(data$infrastructure), function(key) {
        row <- cops_snapshot_infra_row(data$infrastructure[[key]], key,
                                       snapshot_id, observed_at, epoch)
        prior <- infra_latest_map[[row$asset[1L]]]
        changed <- is.null(prior) ||
          !identical(prior$metric_hash[1L], row$metric_hash[1L]) ||
          (epoch - as.integer(prior$observed_epoch[1L])) >= heartbeat
        if (changed) row else NULL
      })
      rows <- Filter(Negate(is.null), rows)
      if (length(rows)) {
        frame <- do.call(rbind, rows)
        DBI::dbAppendTable(con, "infra_history", frame)
        inserted <- inserted + nrow(frame)
        ids <- DBI::dbGetQuery(con, paste(
          "SELECT history_id,asset,metric_hash,observed_epoch FROM infra_history",
          "WHERE snapshot_id=? AND observed_epoch=? ORDER BY history_id DESC"
        ), params = list(snapshot_id, epoch))
        ids <- ids[!duplicated(ids$asset), , drop = FALSE]
        sql <- paste(
          "INSERT INTO infra_latest(asset,metric_hash,observed_epoch,history_id) VALUES(?,?,?,?)",
          "ON CONFLICT(asset) DO UPDATE SET metric_hash=excluded.metric_hash,",
          "observed_epoch=excluded.observed_epoch,history_id=excluded.history_id"
        )
        for (i in seq_len(nrow(ids))) DBI::dbExecute(con, sql, params = unname(as.list(ids[i, c(
          "asset", "metric_hash", "observed_epoch", "history_id"
        )])))
      }
    }
    inserted_rows <- inserted
  })
  cops_snapshot_prune(con, now_epoch = max(epoch, as.integer(Sys.time())))
  list(snapshot_id = snapshot_id, new = is_new, metric_rows = inserted_rows,
       restorable = write_payload || has_payload,
       raw_bytes = length(raw_bytes),
       compressed_bytes = if (write_payload) length(compressed) else NA_integer_)
}

cops_snapshot_record_file <- function(path = COPS_COLLECTION_FILE, reason = "collection",
                                      force_payload = FALSE, con = NULL) {
  if (!file.exists(path)) stop("Snapshot file does not exist: ", path)
  size <- file.info(path)$size
  bytes <- readBin(path, what = "raw", n = size)
  data <- cops_snapshot_parse_raw(bytes)
  cops_snapshot_record(data, bytes, source_path = normalizePath(path, mustWork = FALSE),
                       reason = reason, force_payload = force_payload, con = con)
}

cops_snapshot_list <- function(limit = 50L, restorable_only = TRUE, con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)
  where <- if (isTRUE(restorable_only)) "WHERE restorable=1" else ""
  DBI::dbGetQuery(con, sprintf(paste(
    "SELECT snapshot_id,captured_at,captured_epoch,recorded_at,",
    "node_count,reason,restorable,raw_bytes,compressed_bytes,",
    "restored_count,last_restored_at",
    "FROM snapshot_records %s ORDER BY recorded_at DESC LIMIT ?"
  ), where), params = list(as.integer(limit)))
}

cops_snapshot_node_history <- function(node, since_epoch, limit = 2500L, con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)
  DBI::dbGetQuery(con, paste(
    "SELECT * FROM node_history WHERE lower(node)=lower(?) AND observed_epoch>=?",
    "ORDER BY observed_epoch ASC LIMIT ?"
  ), params = list(as.character(node), as.integer(since_epoch), as.integer(limit)))
}

#' Infrastructure (SNMP) metric history — the same change/heartbeat trend
#' record as node_history, keyed by asset_id.  Empty frame when the store
#' has no rows for the asset yet.
cops_snapshot_infra_history <- function(asset_id, since_epoch = 0L,
                                        limit = 2500L, con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)
  DBI::dbGetQuery(con, paste(
    "SELECT * FROM infra_history WHERE lower(asset)=lower(?) AND observed_epoch>=?",
    "ORDER BY observed_epoch ASC LIMIT ?"
  ), params = list(as.character(asset_id), as.integer(since_epoch),
                   as.integer(limit)))
}

#' Latest normalized infra row per asset — one row per device.
cops_snapshot_infra_latest <- function(con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)
  DBI::dbGetQuery(con, paste(
    "SELECT h.* FROM infra_history h JOIN infra_latest l",
    "ON h.history_id = l.history_id ORDER BY h.asset ASC"
  ))
}

#' Latest normalized node row per node — one row per managed server.
#' Same read contract as cops_snapshot_infra_latest(); used by diagnostics
#' (bin/cops-telemetry-audit) that need the newest stored metric row.
cops_snapshot_node_latest <- function(con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)
  DBI::dbGetQuery(con, paste(
    "SELECT h.* FROM node_history h JOIN node_latest l",
    "ON h.history_id = l.history_id ORDER BY h.node ASC"
  ))
}

cops_snapshot_storage_stats <- function(con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)
  DBI::dbGetQuery(con, paste(
    "SELECT COUNT(*) AS snapshots, SUM(restorable) AS restore_points,",
    "COALESCE(SUM(compressed_bytes),0) AS payload_bytes,",
    "(SELECT COUNT(*) FROM node_history) AS metric_points,",
    "MIN(captured_at) AS oldest_at, MAX(captured_at) AS newest_at FROM snapshot_records"
  ))[1L, , drop = FALSE]
}

cops_snapshot_load <- function(snapshot_id, con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)
  row <- DBI::dbGetQuery(con, paste(
    "SELECT snapshot_id,captured_at,node_count,payload_encoding,payload_blob",
    "FROM snapshot_records WHERE snapshot_id=? AND restorable=1"
  ), params = list(snapshot_id))
  if (!nrow(row) || is.null(row$payload_blob[[1L]])) stop("Restore point is unavailable or expired")
  bytes <- memDecompress(row$payload_blob[[1L]], type = "gzip")
  data <- cops_snapshot_parse_raw(bytes)
  list(record = row[1L, setdiff(names(row), "payload_blob"), drop = FALSE],
       bytes = bytes, data = data)
}

cops_snapshot_restore <- function(snapshot_id, target = COPS_COLLECTION_FILE,
                                  actor = "system", con = NULL) {
  if (!nzchar(snapshot_id) || !file.exists(target)) stop("Active COPS snapshot is unavailable")
  lock_dir <- Sys.getenv("COPS_SNAPSHOT_RESTORE_LOCK", "/run/cops-snapshot-restore.lock")
  if (dir.exists(lock_dir)) {
    age <- suppressWarnings(as.numeric(difftime(Sys.time(), file.info(lock_dir)$mtime, units = "secs")))
    if (is.finite(age) && age > 600) unlink(lock_dir, recursive = TRUE, force = TRUE)
  }
  if (!dir.create(lock_dir, showWarnings = FALSE)) stop("Another snapshot restore is already running")
  on.exit(unlink(lock_dir, recursive = TRUE, force = TRUE), add = TRUE)
  own <- is.null(con)
  if (own) con <- cops_snapshot_db()
  on.exit(if (own) DBI::dbDisconnect(con), add = TRUE)
  cops_snapshot_init(con)

  # Preserve the exact current observation as an emergency rollback point.
  backup <- cops_snapshot_record_file(target, reason = paste0("pre_restore:", actor),
                                      force_payload = TRUE, con = con)
  selected <- cops_snapshot_load(snapshot_id, con = con)
  restore_dir <- cops_snapshot_time_machine_dir()
  if (!dir.exists(restore_dir)) dir.create(restore_dir, recursive = TRUE, mode = "0700")
  restored_path <- file.path(restore_dir, "restored-snapshot.json")
  tmp <- tempfile(".cops-restore-", tmpdir = restore_dir, fileext = ".json")
  on.exit(if (file.exists(tmp)) unlink(tmp), add = TRUE)
  handle <- file(tmp, open = "wb")
  writeBin(selected$bytes, handle)
  close(handle)
  # Parse the staged file before it can replace the live observation.
  staged <- readBin(tmp, "raw", n = file.info(tmp)$size)
  parsed <- cops_snapshot_parse_raw(staged)
  if (!length(parsed$nodes)) stop("Refusing to restore a snapshot with no nodes")
  tryCatch(Sys.chmod(tmp, "0600"), error = function(e) NULL)
  if (!file.rename(tmp, restored_path)) stop("Atomic snapshot materialization failed")
  state <- list(
    active = TRUE,
    snapshot_id = snapshot_id,
    captured_at = selected$record$captured_at[1L],
    activated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    activated_by = actor,
    snapshot_path = restored_path,
    live_source_path = normalizePath(target, mustWork = FALSE),
    backup_snapshot_id = backup$snapshot_id
  )
  state_tmp <- tempfile(".cops-time-machine-", tmpdir = restore_dir, fileext = ".json")
  jsonlite::write_json(state, state_tmp, auto_unbox = TRUE, pretty = TRUE)
  tryCatch(Sys.chmod(state_tmp, "0600"), error = function(e) NULL)
  if (!file.rename(state_tmp, cops_snapshot_time_machine_state_path())) {
    stop("Could not activate the Time Machine pointer")
  }
  if (exists("COPS_CACHE_LAST", inherits = TRUE)) {
    COPS_CACHE_LAST$path <<- NULL
    COPS_CACHE_LAST$mtime <<- NULL
    COPS_CACHE_LAST$size <<- NULL
    COPS_CACHE_LAST$data <<- NULL
  }
  DBI::dbExecute(con, paste(
    "UPDATE snapshot_records SET restored_count=restored_count+1,last_restored_at=?",
    "WHERE snapshot_id=?"
  ), params = list(format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"), snapshot_id))
  list(snapshot_id = snapshot_id, backup_snapshot_id = backup$snapshot_id,
       node_count = length(parsed$nodes), captured_at = selected$record$captured_at[1L],
       snapshot_path = restored_path)
}
