# R/collect.R — three independent collectors: IPMI, SSH, Slurm
#
# Collection order and rules:
#   1. IPMI first (power-state discovery).
#   2. Only nodes with IPMI power == "on" are SSH-validated.
#   3. Powered-off nodes get ssh = "not_attempted_powered_off".
#   4. Slurm is collected independently when clusters are configured.
#   5. Each source has its own status, timestamp, stale timeout, and storage.
#   6. A failure in one source never destroys data from another.

library(jsonlite)

KSL_COLLECTION_DIR <- Sys.getenv("KSL_COLLECTION_DIR", "/etc/ksl-hpc-ops/collection")
KSL_STATE_DIR <- file.path(KSL_COLLECTION_DIR, "state")
KSL_IPMI_DIR <- file.path(KSL_COLLECTION_DIR, "ipmi")
KSL_SSH_DIR <- file.path(KSL_COLLECTION_DIR, "ssh")
KSL_SLURM_DIR <- file.path(KSL_COLLECTION_DIR, "slurm")
KSL_NODES_DIR <- file.path(KSL_COLLECTION_DIR, "nodes")
KSL_MERGED_DIR <- file.path(KSL_COLLECTION_DIR, "merged")
KSL_OOB_HOST <- Sys.getenv("KSL_XCAT_HOST", "")
KSL_RACKS_PATH <- Sys.getenv("KSL_RACKS", "/opt/ksl-hpc-ops/config/racks.csv")
KSL_BMC_CREDS <- Sys.getenv("KSL_BMC_CREDS", "/etc/ksl-hpc/bmc_creds.json")

KSL_STALE_SECONDS <- suppressWarnings(as.numeric(Sys.getenv("KSL_COLLECTION_STALE_SECONDS", "300")))
if (is.na(KSL_STALE_SECONDS) || KSL_STALE_SECONDS < 1) KSL_STALE_SECONDS <- 300

KSL_SOURCE_STATES <- c("collected", "missing", "stale", "failed", "not_configured")
KSL_POWER_STATES <- c("on", "off", "unknown", "bmc_unreachable")
KSL_SSH_STATES <- c("reachable", "authentication_failed", "timeout",
                    "host_key_error", "unreachable",
                    "not_attempted_powered_off", "not_attempted_power_unknown")

ksl_source_max_age <- function(source) {
  # IPMI/SSH run on the 15-minute full sweep. Their freshness window must be
  # longer than that cadence or healthy live records appear STALE between runs.
  defaults <- c(ipmi = 1200, ssh = 1200, slurm = 60)
  fallback <- if (source %in% names(defaults)) defaults[[source]] else KSL_STALE_SECONDS
  value <- suppressWarnings(as.numeric(Sys.getenv(paste0("KSL_", toupper(source), "_STALE_SECONDS"),
                                                   as.character(fallback))))
  if (is.na(value) || value < 1) fallback else value
}

# ---------------------------------------------------------------------------
# Directory helpers
# ---------------------------------------------------------------------------

ksl_ensure_collection_dirs <- function() {
  for (d in c(KSL_COLLECTION_DIR, KSL_STATE_DIR, KSL_IPMI_DIR, KSL_SSH_DIR,
               KSL_SLURM_DIR, KSL_NODES_DIR, KSL_MERGED_DIR)) {
    dir.create(d, showWarnings = FALSE, recursive = TRUE)
  }
}

ksl_write_json_atomic <- function(value, path) {
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = paste0(".", basename(path), "."), tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(jsonlite::toJSON(value, auto_unbox = TRUE, pretty = TRUE,
                              null = "null", na = "null"), tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("cannot atomically replace ", path)
  invisible(path)
}

ksl_timestamp <- function() format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

ksl_parse_timestamp <- function(x) {
  if (is.null(x) || !nzchar(x)) return(as.POSIXct(NA))
  as.POSIXct(sub("Z$", "", x), format = "%Y-%m-%dT%H:%M:%S", tz = "UTC")
}

ksl_record_state <- function(record, max_age = KSL_STALE_SECONDS) {
  if (is.null(record)) return("missing")
  state <- if (is.null(record$state)) "missing" else as.character(record$state)[1]
  if (identical(state, "failed")) return("failed")
  stamp <- record$collected_at
  if (is.null(stamp) || !nzchar(stamp)) return("stale")
  age <- suppressWarnings(as.numeric(difftime(Sys.time(), ksl_parse_timestamp(stamp), units = "secs")))
  if (is.na(age) || age > max_age) return("stale")
  if (state %in% c("done", "collected")) "collected" else state
}

# ---------------------------------------------------------------------------
# Source-state tracking
# ---------------------------------------------------------------------------

ksl_write_source_state <- function(source, state, current = 0, total = 0,
                                   nodes = 0, message = "") {
  ksl_ensure_collection_dirs()
  path <- file.path(KSL_STATE_DIR, paste0(source, ".json"))
  status <- list(
    source = source,
    state = state,
    current = current,
    total = total,
    nodes = nodes,
    message = message,
    updated_at = ksl_timestamp()
  )
  ksl_write_json_atomic(status, path)
}

# Per-node loops call this hundreds of times.  Writing every call turns a fast
# in-memory pass into hundreds of atomic file replacements, so throttle to a
# UI-relevant cadence.  The final call of a loop must pass force = TRUE.
KSL_PROGRESS_MIN_INTERVAL <- 0.35
.ksl_progress_last <- new.env(parent = emptyenv())

ksl_write_source_progress <- function(source, state, current = 0, total = 0,
                                      nodes = 0, message = "", force = FALSE) {
  now <- as.numeric(Sys.time())
  last <- .ksl_progress_last[[source]]
  if (!force && !is.null(last) && (now - last) < KSL_PROGRESS_MIN_INTERVAL) {
    return(invisible(FALSE))
  }
  .ksl_progress_last[[source]] <- now
  ksl_write_source_state(source, state, current = current, total = total,
                         nodes = nodes, message = message)
  invisible(TRUE)
}

ksl_read_source_states <- function() {
  states <- list()
  if (!dir.exists(KSL_STATE_DIR)) return(states)
  for (f in list.files(KSL_STATE_DIR, pattern = "\\.json$", full.names = TRUE)) {
    key <- tools::file_path_sans_ext(basename(f))
    states[[key]] <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                              error = function(e) list(state = "unknown"))
  }
  states
}

ksl_source_stale <- function(source, max_age = KSL_STALE_SECONDS) {
  states <- ksl_read_source_states()
  st <- states[[source]]
  if (is.null(st) || is.null(st$state)) return(TRUE)
  if (identical(st$state, "not_configured")) return(FALSE)
  if (!st$state %in% c("done", "collected")) return(TRUE)
  if (is.null(st$updated_at)) return(TRUE)
  age <- as.numeric(difftime(Sys.time(), ksl_parse_timestamp(st$updated_at), units = "secs"))
  if (is.na(age)) return(TRUE)
  age > max_age
}

# ---------------------------------------------------------------------------
# Inventory helpers
# ---------------------------------------------------------------------------

ksl_read_inventory <- function(path = KSL_RACKS_PATH) {
  if (!file.exists(path)) return(NULL)
  df <- tryCatch(
    read.csv(path, stringsAsFactors = FALSE, strip.white = TRUE,
             na.strings = c("", "NA"), colClasses = "character"),
    error = function(e) NULL
  )
  if (is.null(df) || nrow(df) == 0) return(NULL)

  # Canonical column names include 'hostname'.  Support legacy 'device' as well.
  if ("hostname" %in% names(df) && !("device" %in% names(df))) df$device <- df$hostname
  if ("device" %in% names(df) && !("hostname" %in% names(df))) df$hostname <- df$device

  # Drop any row that literally repeats the header (case-insensitive header row in data).
  is_header <- tolower(trimws(df$hostname[1])) == "hostname" &&
               tolower(trimws(df$rack[1])) == "rack" &&
               tolower(trimws(df$ru[1])) == "ru"
  if (is_header) df <- df[-1, , drop = FALSE]

  # Normalize type to lower case for classification.
  if ("type" %in% names(df)) df$type <- tolower(df$type)
  df
}

ksl_clean_scalar <- function(x, default = "") {
  if (is.null(x) || length(x) == 0 || is.na(x[1])) return(default)
  out <- trimws(as.character(x[1]))
  if (!nzchar(out) || toupper(out) == "NA") default else out
}

ksl_inventory_servers <- function(df) {
  if (is.null(df)) return(character(0))
  type <- if ("type" %in% names(df)) tolower(df$type) else ""
  bmc <- if ("bmc_ip" %in% names(df)) vapply(df$bmc_ip, ksl_clean_scalar, "") else rep("", nrow(df))
  # A configured BMC address defines collection inventory.  This avoids
  # treating rack furniture historically mislabeled CPU (cable-management,
  # KVMs, fibre panels) as servers while still including all real node types.
  valid_bmc <- grepl("^([0-9]{1,3}\\.){3}[0-9]{1,3}$", bmc)
  keep <- type %in% c("cpu", "gpu", "smp", "headnode") & valid_bmc
  df[keep, , drop = FALSE]
}

# ---------------------------------------------------------------------------
# BMC credentials
# ---------------------------------------------------------------------------

ksl_bmc_creds <- function() {
  # The collector only needs the path.  hpcmgmt1 reads its root-only copy and
  # exports IPMI_PASSWORD immediately before exec'ing ipmitool.  The password
  # therefore never appears in an argv, collector record, log, or R object.
  list(path = KSL_BMC_CREDS, username = "root")
}

# Print ordered profiles as id|base64(user)|base64(password). The preferred
# per-node profile is emitted first. This Python runs only on the OOB host;
# passwords never enter R, argv, logs, or frontend JSON.
ksl_bmc_profile_reader <- function(creds_file) {
  paste0(
    "import os,json,base64; c=json.load(open(", shQuote(creds_file), ")); ",
    "p=c.get('profiles') or [{'id':'default','username':c.get('username','root'),'password':c.get('password','')}]; ",
    "want=(c.get('node_credentials') or {}).get(os.environ.get('KSL_NODE','')); ",
    "p=sorted(p,key=lambda x:0 if x.get('id')==want else 1); ",
    "[(print(str(x.get('id','default'))+'|'+base64.b64encode(str(x.get('username','root')).encode()).decode()+'|'+base64.b64encode(str(x.get('password','')).encode()).decode())) for x in p if str(x.get('password',''))]"
  )
}

ksl_remember_bmc_profiles <- function(session, power_results, creds_file) {
  matched <- lapply(power_results, function(x) x$credential_profile)
  matched <- matched[vapply(matched, function(x) length(x) == 1 && nzchar(x), logical(1))]
  if (!length(matched)) return(invisible(TRUE))
  payload <- jsonlite::base64_enc(charToRaw(jsonlite::toJSON(matched, auto_unbox = TRUE)))
  py <- paste0(
    "import sys,json,base64,os,tempfile; p=sys.argv[1]; ",
    "m=json.loads(base64.b64decode(sys.argv[2]).decode()); c=json.load(open(p)); ",
    "n=c.get('node_credentials') or {}; n=n if isinstance(n,dict) else {}; n.update(m); c['node_credentials']=n; d=os.path.dirname(p) or '.'; ",
    "fd,t=tempfile.mkstemp(prefix='.bmc-creds.',dir=d); f=os.fdopen(fd,'w'); ",
    "json.dump(c,f,indent=2); f.write('\\n'); f.close(); os.chmod(t,0o600); os.rename(t,p)"
  )
  res <- exec_remote(session, sprintf("/usr/bin/python3 -c %s %s %s",
                                      shQuote(py), shQuote(creds_file), shQuote(payload)))
  if (res$status != 0) return(invisible(FALSE))

  # Mirror the protected remote file without decoding it in R. This keeps the
  # settings UI's local recovery copy (including learned affinities) current.
  sync_dir <- tempfile("ksl-bmc-creds-sync-")
  dir.create(sync_dir, mode = "0700")
  on.exit(unlink(sync_dir, recursive = TRUE), add = TRUE)
  synced <- tryCatch({
    ssh::scp_download(session, creds_file, to = sync_dir, verbose = FALSE)
    downloaded <- file.path(sync_dir, basename(creds_file))
    if (!file.exists(downloaded)) return(invisible(FALSE))
    Sys.chmod(downloaded, mode = "0600")
    file.copy(downloaded, creds_file, overwrite = TRUE, copy.mode = TRUE)
  }, error = function(e) FALSE)
  if (isTRUE(synced)) Sys.chmod(creds_file, mode = "0600")
  invisible(isTRUE(synced))
}

# ---------------------------------------------------------------------------
# IPMI collector
# ---------------------------------------------------------------------------

ksl_ipmi_power_state <- function(out, err) {
  txt <- tolower(trimws(paste(out, err, collapse = " ")))
  if (grepl("power is on", txt)) return("on")
  if (grepl("power is off", txt)) return("off")
  if (grepl("insufficient resources|unable to establish|timeout|unreachable|no route|cannot connect|no response", txt)) {
    return("bmc_unreachable")
  }
  "unknown"
}

ksl_ipmi_cmd <- function(bmc_ip, creds_file, subcmd, hostname = "") {
  py <- ksl_bmc_profile_reader(creds_file)
  sprintf(paste(
    "set +e; KSL_NODE=%s; export KSL_NODE; _ksl_profiles=$(/usr/bin/python3 -c %s); _ksl_rc=1;",
    "while IFS='|' read -r _ksl_id _ksl_u64 _ksl_p64; do",
    "IPMI_USER=$(printf '%%s' \"$_ksl_u64\" | base64 -d); IPMI_PASSWORD=$(printf '%%s' \"$_ksl_p64\" | base64 -d); export IPMI_PASSWORD;",
    "_ksl_out=$(/usr/bin/timeout 35 /usr/bin/ipmitool -I lanplus -H %s -U \"$IPMI_USER\" -E -N 10 -R 2 -C 17 %s 2>&1); _ksl_rc=$?; printf '%%s\\n' \"$_ksl_out\";",
    # "Unable to establish IPMI session" is also emitted for bad passwords by
    # several BMC vendors, so it must not be classified as a transport failure.
    "[ $_ksl_rc -eq 0 ] && exit 0; [ $_ksl_rc -eq 124 ] && break; printf '%%s' \"$_ksl_out\" | grep -Eqi 'timed? out|no route|could not open socket|connection refused|network is unreachable' && break; done <<KSL_PROFILES",
    "$_ksl_profiles", "KSL_PROFILES", "exit $_ksl_rc", sep = "\n"
  ), shQuote(hostname), shQuote(py), shQuote(bmc_ip), subcmd)
}

ksl_discover_ipmi_power <- function(session, servers, creds_file, workers = 10L) {
  rows <- vapply(seq_len(nrow(servers)), function(i) {
    paste(ksl_clean_scalar(servers$hostname[i]), ksl_clean_scalar(servers$bmc_ip[i]))
  }, "")
  rows <- rows[nzchar(rows) & grepl(" [0-9.]+$", rows)]
  if (length(rows) == 0) return(list())
  workers <- max(1L, min(100L, as.integer(workers)))
  py <- ksl_bmc_profile_reader(creds_file)
  worker <- paste(
    "host=$1; ip=$2; KSL_NODE=$host; export KSL_NODE;",
    "profiles=$(/usr/bin/python3 -c \"$KSL_CREDS_PY\"); rc=1; matched=; out=;",
    "while IFS='|' read -r cid u64 p64; do",
    "[ -n \"$p64\" ] || continue; IPMI_USER=$(printf '%s' \"$u64\" | base64 -d);",
    "IPMI_PASSWORD=$(printf '%s' \"$p64\" | base64 -d); export IPMI_PASSWORD;",
    "out=$(/usr/bin/timeout 35 /usr/bin/ipmitool -I lanplus -H \"$ip\" -U \"$IPMI_USER\" -E -N 10 -R 2 -C 17 chassis power status 2>&1); rc=$?;",
    "if [ $rc -eq 0 ]; then matched=$cid; break; fi;",
    # A different password cannot repair a dead network path. Avoid multiplying
    # the timeout by the number of configured profiles for unreachable BMCs.
    "[ $rc -eq 124 ] && break; printf '%s' \"$out\" | grep -Eqi 'timed? out|no route|could not open socket|connection refused|network is unreachable' && break;",
    "done <<KSL_PROFILES", "$profiles", "KSL_PROFILES",
    "enc=$(printf '%s' \"$out\" | base64 -w0); printf '%s|%s|%s|%s|%s|KSL_END\\n' \"$host\" \"$ip\" \"$rc\" \"$matched\" \"$enc\"",
    sep = "\n"
  )
  cmd <- sprintf(paste(
    "KSL_CREDS_PY=%s; export KSL_CREDS_PY;",
    "cat <<'KSL_IPMI_TARGETS' | xargs -r -P %d -n 2 sh -c %s _",
    "%s", "KSL_IPMI_TARGETS", sep = "\n"
  ), shQuote(py), workers, shQuote(worker), paste(rows, collapse = "\n"))
  res <- exec_remote(session, cmd)
  found <- list()
  for (line in strsplit(res$stdout, "\n", fixed = TRUE)[[1]]) {
    fields <- strsplit(line, "|", fixed = TRUE)[[1]]
    if (length(fields) != 6 || fields[6] != "KSL_END") next
    raw <- tryCatch(rawToChar(jsonlite::base64_dec(fields[5])), error = function(e) "")
    found[[fields[1]]] <- list(ip = fields[2], status = suppressWarnings(as.integer(fields[3])),
                               stdout = raw, stderr = if (fields[3] == "0") "" else raw,
                               power = ksl_ipmi_power_state(raw, ""),
                               credential_profile = fields[4])
  }
  found
}

ksl_collect_ipmi_details <- function(session, servers, power_results, creds_file, workers = 10L) {
  eligible <- vapply(seq_len(nrow(servers)), function(i) {
    host <- ksl_clean_scalar(servers$hostname[i])
    !is.null(power_results[[host]]) && power_results[[host]]$power %in% c("on", "off")
  }, logical(1))
  servers <- servers[eligible, , drop = FALSE]
  if (nrow(servers) == 0) return(list())
  rows <- vapply(seq_len(nrow(servers)), function(i) {
    host <- ksl_clean_scalar(servers$hostname[i])
    paste(host, ksl_clean_scalar(servers$bmc_ip[i]),
          ksl_clean_scalar(power_results[[host]]$credential_profile))
  }, "")
  workers <- max(1L, min(100L, as.integer(workers)))
  py <- ksl_bmc_profile_reader(creds_file)
  worker <- paste(
    "host=$1; ip=$2; cid=$3; KSL_NODE=$host; export KSL_NODE;",
    "profiles=$(/usr/bin/python3 -c \"$KSL_CREDS_PY\");",
    "line=$(printf '%s\\n' \"$profiles\" | awk -F'|' -v id=\"$cid\" '$1==id {print; exit}');",
    "[ -n \"$line\" ] || line=$(printf '%s\\n' \"$profiles\" | sed -n '1p');",
    "u64=$(printf '%s' \"$line\" | cut -d'|' -f2); p64=$(printf '%s' \"$line\" | cut -d'|' -f3);",
    "IPMI_USER=$(printf '%s' \"$u64\" | base64 -d); IPMI_PASSWORD=$(printf '%s' \"$p64\" | base64 -d); export IPMI_PASSWORD;",
    "exec >\"$KSL_IPMI_TMP/$host\"; run_ipmi() {",
    "out=$(/usr/bin/timeout 35 /usr/bin/ipmitool -I lanplus -H \"$ip\" -U \"$IPMI_USER\" -E -N 10 -R 2 -C 17 \"$@\" 2>&1);",
    "printf '%s' \"$out\" | base64 -w0; };",
    "printf '%s|%s|' \"$host\" \"$ip\"; run_ipmi sdr list; printf '|';",
    "run_ipmi sensor list; printf '|'; run_ipmi fru print 0; printf '|';",
    # Bounded SEL: aged Dell BMCs hold thousands of entries and a full elist
    # dominates the per-node cost.  The node drawer loads full SEL on demand via
    # the dedicated SEL path, so the bulk pass only needs recent events.
    "run_ipmi sel elist last 50; printf '|'; run_ipmi mc info; printf '|KSL_END\\n'"
  )
  cmd <- sprintf(paste(
    "KSL_CREDS_PY=%s; KSL_IPMI_TMP=$(mktemp -d); trap 'rm -rf \"$KSL_IPMI_TMP\"' EXIT; export KSL_CREDS_PY KSL_IPMI_TMP;",
    "cat <<'KSL_IPMI_TARGETS' | xargs -r -P %d -n 3 sh -c %s _",
    "%s", "KSL_IPMI_TARGETS", "cat \"$KSL_IPMI_TMP\"/*", sep = "\n"
  ), shQuote(py), workers, shQuote(worker), paste(rows, collapse = "\n"))
  res <- exec_remote(session, cmd)
  decode <- function(x) tryCatch(rawToChar(jsonlite::base64_dec(x)), error = function(e) "")
  found <- list()
  for (line in strsplit(res$stdout, "\n", fixed = TRUE)[[1]]) {
    fields <- strsplit(line, "|", fixed = TRUE)[[1]]
    if (length(fields) != 8 || fields[8] != "KSL_END") next
    raw <- lapply(fields[3:7], decode)
    found[[fields[1]]] <- list(
      sdr = list(status = 0L, summary = ksl_ipmi_sensor_summary(raw[[1]]), raw = raw[[1]],
                 fans = ksl_ipmi_fans(raw[[1]])),
      sensors = list(status = 0L, raw = raw[[2]], temperatures = ksl_ipmi_temperatures(raw[[2]])),
      fru = list(status = 0L, raw = raw[[3]], product_name = ksl_first_match("Product Name\\s*:\\s*(.+)", raw[[3]], "")),
      # `count` is the recent-window size, not the lifetime total: the bulk pass
      # requests only the last 50 entries.  Flagged so no consumer reports it as
      # a complete SEL depth.
      sel = list(status = 0L, raw = raw[[4]], bounded = TRUE, window = 50L,
                 count = length(grep("\\|", strsplit(raw[[4]], "\\n")[[1]]))),
      mc_info = list(status = 0L, raw = raw[[5]],
                     manufacturer = ksl_first_match("Manufacturer Name\\s*:\\s*(.+)", raw[[5]], ""),
                     fw = ksl_first_match("FW Revision\\s*:\\s*(.+)", raw[[5]], "")))
  }
  found
}

#' Resolve the parallel fan-out for a collector.
#'
#' IPMI and SSH have very different cost profiles: a BMC RMCP+ handshake is slow
#' and rate-limited, while sshd on a compute node is cheap.  They therefore get
#' independent knobs.  Existing `ipmi.max_workers` config keeps working; the SSH
#' fan-out falls back to it only when no dedicated value is set.
ksl_worker_count <- function(kind = c("ipmi", "ssh"), cfg = NULL) {
  kind <- match.arg(kind)
  if (is.null(cfg)) cfg <- ksl_load_clusters()
  defaults <- list(ipmi = 24L, ssh = 32L)
  raw <- if (identical(kind, "ssh")) {
    if (!is.null(cfg$ssh$max_workers)) cfg$ssh$max_workers else NULL
  } else {
    if (!is.null(cfg$ipmi$max_workers)) cfg$ipmi$max_workers else NULL
  }
  # SSH inherits the IPMI setting only if it was raised above the old default.
  if (is.null(raw) && identical(kind, "ssh") && !is.null(cfg$ipmi$max_workers)) {
    inherited <- suppressWarnings(as.integer(cfg$ipmi$max_workers))
    if (!is.na(inherited) && inherited > defaults$ssh) raw <- inherited
  }
  value <- suppressWarnings(as.integer(raw)[1])
  if (length(value) == 0 || is.na(value) || value < 1L) value <- defaults[[kind]]
  max(1L, min(128L, value))
}

ksl_configured_oob_host <- function() {
  if (nzchar(KSL_OOB_HOST)) return(KSL_OOB_HOST)
  cfg <- ksl_load_clusters()
  host <- ksl_clean_scalar(cfg$ipmi$oob_execution_node)
  if (!nzchar(host)) host <- ksl_clean_scalar(cfg$ipmi$collector_host)
  if (!nzchar(host)) host <- "hpcmgmt2"
  host
}

ksl_collect_ipmi <- function(racks = NULL, host = NULL, user = "root",
                             keyfile = NULL) {
  ksl_ensure_collection_dirs()
  ksl_write_source_state("ipmi", "running", current = 0, total = 0,
                         message = "connecting to OOB host")

  if (is.null(host) || !nzchar(host)) host <- ksl_configured_oob_host()
  session <- connect_oob(host = host, user = user, keyfile = keyfile)
  on.exit(disconnect_remote(session))
  if (is.null(session)) {
    ksl_write_source_state("ipmi", "failed", message = "cannot connect to OOB host")
    return(invisible(NULL))
  }

  creds <- ksl_bmc_creds()
  cred_check <- exec_remote(session, sprintf("test -r %s", shQuote(creds$path)))
  if (cred_check$status != 0) {
    ksl_write_source_state("ipmi", "failed", message = "BMC credential file unavailable on OOB host")
    return(invisible(NULL))
  }

  if (is.null(racks)) racks <- ksl_read_inventory()
  servers <- ksl_inventory_servers(racks)
  total <- nrow(servers)
  if (total == 0) {
    ksl_write_source_state("ipmi", "done", total = 0, nodes = 0,
                           message = "no servers in inventory")
    return(invisible(NULL))
  }

  on_count <- 0
  off_count <- 0
  unreachable_count <- 0

  cfg <- ksl_load_clusters()
  workers <- ksl_worker_count("ipmi", cfg)
  ksl_write_source_state("ipmi", "running", current = 0, total = total, nodes = 0,
                         message = sprintf("power discovery across %d BMCs (%d parallel)",
                                           total, workers))
  # Complete power discovery for the entire configured BMC inventory before
  # any detailed telemetry or any later SSH validation begins.
  power_results <- ksl_discover_ipmi_power(session, servers, creds$path, workers)
  if (!ksl_remember_bmc_profiles(session, power_results, creds$path)) {
    warning("BMC power discovery succeeded but profile affinity could not be saved")
  }
  power_values <- vapply(power_results, function(x) x$power, "")
  ksl_write_source_state("ipmi", "running", current = 0, total = total,
                         nodes = length(power_results),
                         message = sprintf("power discovery complete: %d on, %d off, %d BMC unreachable/unknown; collecting BMC telemetry",
                           sum(power_values == "on"), sum(power_values == "off"),
                           sum(!power_values %in% c("on", "off"))))
  detail_results <- ksl_collect_ipmi_details(session, servers, power_results, creds$path, workers)

  for (i in seq_len(total)) {
    hostname <- ksl_clean_scalar(servers$hostname[i])
    if (!nzchar(hostname)) next

    ksl_write_source_progress("ipmi", "running", current = i, total = total,
                              nodes = 0, message = sprintf("recording %s", hostname))

    rec <- list(
      hostname = hostname,
      bmc_ip = "",
      bmc_user = creds$username,
      power = "unknown",
      collected_at = ksl_timestamp(),
      state = "unknown"
    )

    bmc_ip <- if ("bmc_ip" %in% names(servers)) ksl_clean_scalar(servers$bmc_ip[i]) else ""
    low_bw <- if ("low_bw" %in% names(servers)) ksl_clean_scalar(servers$low_bw[i]) else ""
    if (!nzchar(low_bw)) low_bw <- ksl_legacy_name(hostname)
    if (!nzchar(bmc_ip)) bmc_ip <- ksl_resolve_bmc_ip(hostname, low_bw)

    rec$bmc_ip <- bmc_ip

    if (!nzchar(bmc_ip)) {
      rec$power <- "bmc_unreachable"
      rec$state <- "missing_bmc"
      rec$bmc_check <- "NO BMC IP"
      unreachable_count <- unreachable_count + 1
    } else {
      res <- power_results[[hostname]]
      if (is.null(res)) res <- list(status = 1L, stdout = "", stderr = "missing discovery result", power = "bmc_unreachable")
      rec$power <- res$power
      rec$power_status <- rec$power
      rec$raw_stdout <- res$stdout
      rec$raw_stderr <- res$stderr

      if (rec$power == "on") {
        on_count <- on_count + 1
        rec$state <- "collected"
        rec$bmc_check <- "lanplus"
        # Collect additional IPMI telemetry only when the OS is off is still useful,
        # but some extra commands can fail on unreachable BMCs.  Run them for on/off.
        details <- detail_results[[hostname]]
        if (!is.null(details)) for (key in names(details)) rec[[key]] <- details[[key]]
      } else if (rec$power == "off") {
        off_count <- off_count + 1
        rec$state <- "collected"
        rec$bmc_check <- "lanplus"
        details <- detail_results[[hostname]]
        if (!is.null(details)) for (key in names(details)) rec[[key]] <- details[[key]]
      } else {
        rec$state <- "failed"
        rec$bmc_check <- rec$power
        if (rec$power == "bmc_unreachable") unreachable_count <- unreachable_count + 1
      }
    }

    ipmi_file <- file.path(KSL_IPMI_DIR, paste0(hostname, ".json"))
    ksl_write_json_atomic(rec, ipmi_file)
  }

  ksl_write_source_state("ipmi", "done", current = total, total = total,
                         nodes = on_count,
                         message = sprintf("%d on, %d off, %d bmc_unreachable",
                                           on_count, off_count, unreachable_count))
  invisible(NULL)
}

ksl_ipmi_sdr <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$path, "sdr list"))
  list(status = res$status, summary = ksl_ipmi_sensor_summary(res$stdout), raw = res$stdout)
}

ksl_ipmi_sensors <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$path, "sensor list"))
  list(status = res$status, raw = res$stdout,
       temperatures = ksl_ipmi_temperatures(res$stdout))
}

ksl_ipmi_fru <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$path, "fru print 0"))
  list(status = res$status, raw = res$stdout,
       product_name = ksl_first_match("Product Name\\s*:\\s*(.+)", res$stdout, ""))
}

ksl_ipmi_sel <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$path, "sel elist"))
  list(status = res$status, raw = res$stdout,
       count = length(grep("\\|", unlist(strsplit(res$stdout, "\\n")))))
}

ksl_ipmi_mc_info <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$path, "mc info"))
  list(status = res$status, raw = res$stdout,
       manufacturer = ksl_first_match("Manufacturer Name\\s*:\\s*(.+)", res$stdout, ""),
       fw = ksl_first_match("FW Revision\\s*:\\s*(.+)", res$stdout, ""))
}

ksl_ipmi_sensor_summary <- function(txt) {
  if (!nzchar(txt)) return(list())
  lines <- strsplit(txt, "\n")[[1]]
  lines <- trimws(lines[nzchar(lines)])
  list(
    sensor_count = length(lines),
    has_temp = any(grepl("temp|temperature|inlet|exhaust", lines, ignore.case = TRUE)),
    has_fan = any(grepl("fan", lines, ignore.case = TRUE)),
    has_psu = any(grepl("psu|power supply", lines, ignore.case = TRUE))
  )
}

ksl_ipmi_temperatures <- function(txt) {
  if (!nzchar(txt)) return(list())
  lines <- strsplit(txt, "\n")[[1]]
  lines <- trimws(lines[nzchar(lines)])
  temps <- list()
  for (l in lines) {
    if (grepl("temp|inlet|exhaust", l, ignore.case = TRUE)) {
      fields <- trimws(strsplit(l, "|", fixed = TRUE)[[1]])
      if (length(fields) < 2 || !nzchar(fields[2]) || tolower(fields[2]) == "na") next
      val <- ksl_first_match("(-?\\d+(?:\\.\\d+)?)", fields[2], "")
      if (nzchar(val)) {
        name <- fields[1]
        temps[[length(temps) + 1]] <- list(name = name, value = as.numeric(val))
      }
    }
  }
  temps
}

ksl_ipmi_fans <- function(txt) {
  if (!nzchar(txt)) return(list())
  lines <- trimws(strsplit(txt, "\n", fixed = TRUE)[[1]])
  fans <- list()
  for (line in lines[nzchar(lines)]) {
    fields <- trimws(strsplit(line, "|", fixed = TRUE)[[1]])
    if (length(fields) < 2 || !grepl("fan", fields[1], ignore.case = TRUE) ||
        !grepl("rpm", fields[2], ignore.case = TRUE)) next
    rpm <- suppressWarnings(as.numeric(ksl_first_match("([0-9]+(?:\\.[0-9]+)?)", fields[2], "")))
    if (is.finite(rpm)) fans[[length(fans) + 1L]] <- list(name = fields[1], rpm = rpm)
  }
  fans
}

# ---------------------------------------------------------------------------
# SSH node collector
# ---------------------------------------------------------------------------

#' Read existing IPMI result to decide whether to attempt SSH.
ksl_ipmi_for_node <- function(hostname) {
  ipmi_file <- file.path(KSL_IPMI_DIR, paste0(hostname, ".json"))
  if (!file.exists(ipmi_file)) return(NULL)
  tryCatch(jsonlite::fromJSON(ipmi_file, simplifyVector = FALSE),
           error = function(e) NULL)
}

ksl_classify_ssh_error <- function(status, err) {
  err <- tolower(err)
  if (grepl("permission denied|authentication failed|no supported authentication", err)) return("authentication_failed")
  if (grepl("host key verification failed|remote host identification has changed|host key", err)) return("host_key_error")
  if (grepl("connection timed out|operation timed out|timeout", err)) return("timeout")
  if (status == 255) {
    if (grepl("no route", err)) return("unreachable")
    if (grepl("connection refused", err)) return("unreachable")
    return("unreachable")
  }
  if (grepl("no route|unreachable|refused", err)) return("unreachable")
  "unreachable"
}

# Remote node probe. Emitted once per node inside a single SSH session so that
# reachability and every telemetry section are collected in one round trip.
# Kept as a static constant: never interpolate untrusted input into it.
KSL_SSH_PROBE <- paste(
  'printf "__KSL_HOST__\\n"; hostname 2>/dev/null',
  'printf "__KSL_OS__\\n"; cat /etc/os-release 2>/dev/null; uptime 2>/dev/null',
  'printf "__KSL_HW__\\n"; nproc 2>/dev/null; printf "%s\\n" "---"; free -m 2>/dev/null; printf "%s\\n" "---"; cat /proc/loadavg 2>/dev/null',
  'printf "__KSL_FS__\\n"; df -h -x tmpfs -x devtmpfs 2>/dev/null | head -20',
  'printf "__KSL_GPU__\\n"; nvidia-smi 2>/dev/null | grep -m1 Driver.Version; nvidia-smi --query-gpu=index,name,uuid,pci.bus_id,driver_version,temperature.gpu,utilization.gpu,utilization.memory,memory.total,memory.used,power.draw,power.limit,fan.speed,clocks.current.graphics,clocks.current.memory,pstate --format=csv,noheader,nounits 2>/dev/null',
  'printf "__KSL_DETAIL__\\n"; for f in sys_vendor product_name product_serial bios_version board_name board_serial; do printf "%s=" "$f"; cat /sys/class/dmi/id/$f 2>/dev/null; done',
  'printf "SERVICES\\n"; systemctl --failed --no-legend --plain 2>/dev/null | head -20',
  'printf "NETWORK\\n"; ip -brief address 2>/dev/null',
  sep = "\n"
)

#' Validate SSH and collect node telemetry for the powered-on set in ONE
#' parallel pass on the OOB host.
#'
#' Each worker opens a single SSH session that both proves reachability and
#' emits every telemetry section, so N nodes cost N parallel SSH handshakes
#' instead of 2N serial ones.
#'
#' @return named list per host: list(target, status, stdout, stderr, probe)
ksl_validate_powered_on_ssh <- function(session, servers, workers = 32L) {
  rows <- character(0)
  for (i in seq_len(nrow(servers))) {
    host <- ksl_clean_scalar(servers$hostname[i])
    ipmi <- ksl_ipmi_for_node(host)
    if (is.null(ipmi) || !identical(ipmi$power, "on")) next
    target <- if ("high_bw" %in% names(servers)) ksl_clean_scalar(servers$high_bw[i]) else ""
    if (!nzchar(target)) target <- host
    rows <- c(rows, paste(host, target))
  }
  if (length(rows) == 0) return(list())
  workers <- max(1L, min(128L, as.integer(workers)))
  # base64 keeps the probe free of quoting hazards across two shell hops.
  probe_b64 <- jsonlite::base64_enc(charToRaw(KSL_SSH_PROBE))
  worker <- paste(
    "host=$1; target=$2;",
    "out=$(ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no",
    "  \"$target\" \"printf '%s' '$KSL_SSH_PROBE_B64' | base64 -d | /bin/sh\" 2>&1); rc=$?;",
    "printf '%s|%s|%s|%s|KSL_END\\n' \"$host\" \"$target\" \"$rc\" \"$(printf '%s' \"$out\" | base64 -w0)\" >\"$KSL_SSH_TMP/$host\""
  )
  cmd <- sprintf(paste(
    "KSL_SSH_PROBE_B64=%s; export KSL_SSH_PROBE_B64;",
    "KSL_SSH_TMP=$(mktemp -d); trap 'rm -rf \"$KSL_SSH_TMP\"' EXIT; export KSL_SSH_TMP;",
    "cat <<'KSL_SSH_TARGETS' | xargs -r -P %d -n 2 sh -c %s _",
    "%s", "KSL_SSH_TARGETS", "cat \"$KSL_SSH_TMP\"/*", sep = "\n"
  ), shQuote(probe_b64), workers, shQuote(worker), paste(rows, collapse = "\n"))
  res <- exec_remote(session, cmd)
  found <- list()
  for (line in strsplit(res$stdout, "\n", fixed = TRUE)[[1]]) {
    fields <- strsplit(line, "|", fixed = TRUE)[[1]]
    if (length(fields) != 5 || fields[5] != "KSL_END") next
    raw <- tryCatch(rawToChar(jsonlite::base64_dec(fields[4])), error = function(e) "")
    rc <- suppressWarnings(as.integer(fields[3]))
    # The probe output carries its own markers, so login banners that precede
    # __KSL_HOST__ are ignored rather than mistaken for telemetry or failure.
    sections <- if (identical(rc, 0L)) ksl_parse_probe_sections(raw) else NULL
    reported <- if (!is.null(sections)) trimws(sections$host) else ""
    found[[fields[1]]] <- list(target = fields[2], status = rc,
                               stdout = reported,
                               stderr = if (identical(rc, 0L)) "" else raw,
                               probe = sections)
  }
  found
}

ksl_collect_ssh <- function(racks = NULL, host = NULL, user = "root", keyfile = NULL) {
  ksl_ensure_collection_dirs()
  ksl_write_source_state("ssh", "running", current = 0, total = 0,
                         message = "connecting to OOB host")

  if (is.null(host) || !nzchar(host)) host <- ksl_configured_oob_host()
  session <- connect_oob(host = host, user = user, keyfile = keyfile)
  on.exit(disconnect_remote(session))
  if (is.null(session)) {
    ksl_write_source_state("ssh", "failed", message = "cannot connect to OOB host")
    return(invisible(NULL))
  }

  if (is.null(racks)) racks <- ksl_read_inventory()
  servers <- ksl_inventory_servers(racks)
  total <- nrow(servers)
  if (total == 0) {
    ksl_write_source_state("ssh", "done", total = 0, nodes = 0,
                           message = "no servers in inventory")
    return(invisible(NULL))
  }

  reachable_count <- 0
  skipped_count <- 0
  unknown_skip_count <- 0
  failed_count <- 0
  cfg <- ksl_load_clusters()
  workers <- ksl_worker_count("ssh", cfg)
  ksl_write_source_state("ssh", "running", current = 0, total = total, nodes = 0,
                         message = sprintf("validating and probing powered-on nodes (%d parallel)",
                                           workers))
  validations <- ksl_validate_powered_on_ssh(session, servers, workers)

  for (i in seq_len(total)) {
    hostname <- ksl_clean_scalar(servers$hostname[i])
    if (!nzchar(hostname)) next

    ksl_write_source_progress("ssh", "running", current = i, total = total,
                              nodes = reachable_count,
                              message = sprintf("recording %s", hostname))

    rec <- list(
      hostname = hostname,
      collected_at = ksl_timestamp(),
      state = "unknown",
      ssh_status = "unknown"
    )

    # IPMI-first is a hard gate: only an explicit, current power=on result may
    # enter the SSH target set.  Missing/failed/unknown IPMI is never treated
    # as evidence that an operating system is available.
    ipmi <- ksl_ipmi_for_node(hostname)
    power <- if (is.null(ipmi) || is.null(ipmi$power)) "unknown" else as.character(ipmi$power)[1]
    rec$power <- power
    if (identical(power, "off")) {
      rec$ssh_status <- "not_attempted_powered_off"
      rec$state <- "collected"
      skipped_count <- skipped_count + 1
    } else if (!identical(power, "on")) {
      rec$ssh_status <- "not_attempted_power_unknown"
      rec$state <- if (identical(power, "bmc_unreachable")) "failed" else "missing"
      unknown_skip_count <- unknown_skip_count + 1
    } else {
      ssh_target <- if ("high_bw" %in% names(servers)) ksl_clean_scalar(servers$high_bw[i]) else ""
      if (!nzchar(ssh_target)) ssh_target <- hostname
      # Basic reachability was validated for the complete powered-on set before
      # this telemetry loop began.
      res <- validations[[hostname]]
      if (is.null(res)) res <- list(status = 255L, stdout = "", stderr = "SSH validation result missing")
      if (res$status == 0 && grepl("\\S", res$stdout)) {
        rec$reachable <- TRUE
        rec$ssh_status <- "reachable"
        rec$hostname_reported <- trimws(res$stdout)

        # Telemetry arrived with the reachability proof in the same parallel
        # SSH session.  Only legacy/stubbed validators lack it, in which case
        # we fall back to a single extra session for this node.
        parts <- res$probe
        probe_status <- 0L
        if (is.null(parts)) {
          probe_b64 <- jsonlite::base64_enc(charToRaw(KSL_SSH_PROBE))
          probe_cmd <- sprintf(
            "ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s %s",
            shQuote(ssh_target),
            shQuote(sprintf("printf '%%s' '%s' | base64 -d | /bin/sh", probe_b64)))
          probe <- exec_remote(session, probe_cmd)
          parts <- ksl_parse_probe_sections(probe$stdout)
          probe_status <- probe$status
        }
        rec$os <- ksl_parse_os_release(parts$os)
        rec$uptime <- ksl_first_match("up ([^,]+)", parts$os, "")
        rec$hardware <- ksl_parse_ssh_hardware(parts$hw)
        rec$filesystems <- ksl_parse_filesystems(parts$fs)
        rec$gpu <- ksl_parse_nvidia_smi(parts$gpu)
        rec$node_telemetry <- list(status = probe_status, raw = parts$detail)

        rec$state <- "collected"
        reachable_count <- reachable_count + 1
      } else {
        rec$reachable <- FALSE
        rec$ssh_status <- ksl_classify_ssh_error(res$status, res$stderr)
        rec$state <- "failed"
        rec$ssh_error <- res$stderr
        failed_count <- failed_count + 1
      }
    }

    ssh_file <- file.path(KSL_SSH_DIR, paste0(hostname, ".json"))
    ksl_write_json_atomic(rec, ssh_file)
  }

  ksl_write_source_state("ssh", "done", current = total, total = total,
                         nodes = reachable_count,
                         message = sprintf("%d reachable, %d powered off, %d power unknown/BMC unreachable, %d SSH failed",
                                           reachable_count, skipped_count, unknown_skip_count, failed_count))
  invisible(NULL)
}

ksl_parse_probe_sections <- function(txt) {
  names <- c("host", "os", "hw", "fs", "gpu", "detail")
  markers <- paste0("__KSL_", toupper(names), "__")
  out <- setNames(as.list(rep("", length(names))), names)
  for (i in seq_along(names)) {
    start <- regexpr(markers[i], txt, fixed = TRUE)[1]
    if (start < 0) next
    from <- start + nchar(markers[i])
    remaining <- if (i < length(markers)) markers[(i + 1):length(markers)] else character(0)
    next_starts <- vapply(remaining, function(m) regexpr(m, txt, fixed = TRUE)[1], 0L)
    next_starts <- next_starts[next_starts > from]
    to <- if (length(next_starts)) min(next_starts) - 1L else nchar(txt)
    out[[names[i]]] <- trimws(substr(txt, from, to))
  }
  out
}

ksl_parse_os_release <- function(txt) {
  if (!nzchar(txt)) return(list(name = "unknown", version = "unknown"))
  id <- ksl_first_match('(?:^|\\n)ID="?([^"\\n]+)"?', txt, "unknown")
  version <- ksl_first_match('(?:^|\\n)VERSION_ID="?([^"\\n]+)"?', txt, "unknown")
  list(name = id, version = version, raw = trimws(txt))
}

ksl_parse_ssh_hardware <- function(txt) {
  parts <- strsplit(txt, "---", fixed = TRUE)[[1]]
  cpu_cores <- suppressWarnings(tryCatch(as.integer(trimws(parts[1])), error = function(e) NA))
  free_lines <- if (length(parts) >= 2) unlist(strsplit(parts[2], "\n")) else character(0)
  load <- if (length(parts) >= 3) trimws(parts[3]) else ""
  free_txt <- paste(free_lines, collapse = "\n")
  mem_line <- grep("^Mem:", trimws(free_lines), value = TRUE)
  mem_fields <- if (length(mem_line)) strsplit(trimws(mem_line[1]), "[[:space:]]+")[[1]] else character(0)
  mem_total <- suppressWarnings(if (length(mem_fields) >= 2) as.integer(mem_fields[2]) else NA_integer_)
  # `free -m`: Mem total used free shared buff/cache available.
  mem_available <- suppressWarnings(if (length(mem_fields) >= 7) as.integer(mem_fields[7])
                                    else if (length(mem_fields) >= 4) as.integer(mem_fields[4]) else NA_integer_)
  list(cpu_cores = cpu_cores,
       memory_mb = list(total = if (!is.na(mem_total)) as.character(mem_total) else "",
                        free = if (!is.na(mem_available)) as.character(mem_available) else "",
                        kind = "available"),
       loadavg = load)
}

ksl_parse_node_detail <- function(txt) {
  field <- function(name) ksl_first_match(paste0("(?m)^", name, "=([^\\n]*)"), txt, "")
  list(manufacturer = field("sys_vendor"), model = field("product_name"),
       serial = field("product_serial"), bios_version = field("bios_version"),
       board = field("board_name"), board_serial = field("board_serial"))
}

ksl_parse_filesystems <- function(txt) {
  lines <- strsplit(txt, "\n")[[1]]
  if (length(lines) < 2) return(list())
  lines <- trimws(lines)
  out <- list()
  for (l in lines[-1]) {
    f <- strsplit(l, "[[:space:]]+")[[1]]
    if (length(f) >= 6) {
      out[[length(out) + 1]] <- list(device = f[1], size = f[2], used = f[3],
                                       avail = f[4], percent = f[5], mount = f[6])
    }
  }
  out
}

ksl_parse_nvidia_smi <- function(txt) {
  if (!nzchar(txt)) return(list(present = FALSE))
  lines <- strsplit(txt, "\n")[[1]]
  lines <- trimws(lines[nzchar(lines)])
  header <- grep("Driver Version", lines, value = TRUE, fixed = TRUE)
  driver <- if (length(header)) ksl_first_match("Driver Version:[[:space:]]*([^[:space:]|]+)", header[1], "") else ""
  cuda <- if (length(header)) ksl_first_match("CUDA Version:[[:space:]]*([^[:space:]|]+)", header[1], "") else ""
  lines <- lines[!grepl("Driver Version", lines, fixed = TRUE)]
  gpus <- list()
  for (l in lines) {
    f <- strsplit(l, ",", fixed = TRUE)[[1]]
    f <- trimws(f)
    if (length(f) >= 16) {
      gpus[[length(gpus) + 1]] <- list(
        index = suppressWarnings(as.integer(f[1])),
        name = f[2], brand = f[2], uuid = f[3], pci = f[4],
        driver_version = f[5],
        temperature_c = suppressWarnings(as.numeric(f[6])),
        utilization_pct = suppressWarnings(as.numeric(f[7])),
        utilization_memory_pct = suppressWarnings(as.numeric(f[8])),
        memory_total_mb = suppressWarnings(as.numeric(f[9])),
        memory_used_mb = suppressWarnings(as.numeric(f[10])),
        power_w = suppressWarnings(as.numeric(f[11])),
        power_limit_w = suppressWarnings(as.numeric(f[12])),
        fan_pct = suppressWarnings(as.numeric(f[13])),
        clock_gr_mhz = suppressWarnings(as.numeric(f[14])),
        clock_mem_mhz = suppressWarnings(as.numeric(f[15])),
        pstate = f[16]
      )
    } else if (length(f) >= 5) {
      # Backward-compatible parser for snapshots collected by older probes.
      gpus[[length(gpus) + 1]] <- list(
        index = length(gpus), name = f[1], brand = f[1],
        temperature_c = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[2]))),
        utilization_pct = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[3]))),
        memory_total_mb = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[4]))),
        memory_used_mb = suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[5]))),
        power_w = if (length(f) >= 6) suppressWarnings(as.numeric(gsub("[^0-9.-]", "", f[6]))) else NA_real_
      )
    }
  }
  list(present = length(gpus) > 0, gpus = gpus,
       driver_version = if (nzchar(driver)) driver else if (length(gpus)) gpus[[1]]$driver_version else NULL,
       cuda_version = if (nzchar(cuda)) cuda else NULL)
}

ksl_first_match <- function(pattern, txt, default = "") {
  if (!nzchar(txt)) return(default)
  m <- regmatches(txt, regexpr(pattern, txt, perl = TRUE))
  if (length(m) == 0 || length(m[[1]]) == 0) return(default)
  m <- m[[1]][1]
  if (is.na(m) || !nzchar(m)) return(default)
  sub(pattern, "\\1", m, perl = TRUE)
}

# ---------------------------------------------------------------------------
# Slurm collector
# ---------------------------------------------------------------------------

ksl_collect_slurm <- function(clusters = NULL, keyfile = NULL) {
  ksl_ensure_collection_dirs()

  if (is.null(clusters)) clusters <- ksl_load_clusters()
  if (is.null(clusters$clusters) || length(clusters$clusters) == 0) {
    ksl_write_source_state("slurm", "not_configured", message = "no clusters configured")
    return(invisible(NULL))
  }

  total <- length(clusters$clusters)
  for (i in seq_len(total)) {
    cl <- clusters$clusters[[i]]
    name <- cl$name
    login <- if (!is.null(cl$login_node)) cl$login_node else if (!is.null(cl$head_node)) cl$head_node else name
    user <- if (!is.null(cl$ssh_user)) cl$ssh_user else if (!is.null(cl$ssh_username)) cl$ssh_username else "root"
    out_dir <- file.path(KSL_SLURM_DIR, name)
    dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

    ksl_write_source_state("slurm", "running", current = i, total = total,
                           message = sprintf("collecting %s from %s", name, login))

    session <- connect_cluster(login, user = user, keyfile = keyfile)
    if (is.null(session)) {
      ksl_write_source_state("slurm", "failed", current = i, total = total,
                             message = sprintf("cannot SSH to %s", login))
      next
    }
    on.exit(disconnect_remote(session))

    rec <- list(
      cluster = name,
      display_name = if (!is.null(cl$public_name)) cl$public_name else name,
      login_node = login,
      collected_at = ksl_timestamp(),
      state = "collected"
    )

    rec$sinfo <- exec_remote(session, "sinfo -N -l -r")
    rec$scontrol <- exec_remote(session, "scontrol show nodes")
    # Emit one delimiter-safe row per active job placement. Expanding the
    # nodelist remotely means the drawer can index jobs without running any
    # scheduler command when a node is clicked.
    rec$squeue <- exec_remote(session, paste0(
      "squeue -h -a -t RUNNING,COMPLETING -o '%i|%u|%a|%j|%T|%M|%l|%L|%C|%P|%b|%N' | ",
      "while IFS='|' read -r jid usr acct jname state runtime timelimit timeleft cpus part gres nodes; do ",
      "scontrol show hostnames \"$nodes\" 2>/dev/null | while read -r node; do ",
      "printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\\n' ",
      "\"$jid\" \"$usr\" \"$acct\" \"$jname\" \"$state\" \"$runtime\" \"$timelimit\" \"$timeleft\" \"$cpus\" \"$part\" \"$gres\" \"$node\"; ",
      "done; done"))
    rec$sacct <- exec_remote(session, "sacct -X -S now-1day --state=RUNNING,PENDING,COMPLETING -n -P 2>/dev/null")
    rec$partitions <- exec_remote(session, "scontrol show partition")

    ksl_write_json_atomic(rec, file.path(out_dir, "slurm.json"))
    disconnect_remote(session)
  }

  ksl_write_source_state("slurm", "done", current = total, total = total,
                         message = "complete")
  invisible(NULL)
}

ksl_slurm_clusters_from_cache <- function() {
  files <- list.files(KSL_SLURM_DIR, pattern = "slurm\\.json$", recursive = TRUE,
                      full.names = TRUE)
  found <- list()
  for (f in files) {
    rec <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
    if (is.null(rec) || !nzchar(ksl_clean_scalar(rec$cluster)) ||
        !nzchar(ksl_clean_scalar(rec$login_node))) next
    found[[length(found) + 1L]] <- list(
      name = ksl_clean_scalar(rec$cluster),
      public_name = ksl_clean_scalar(rec$display_name, ksl_clean_scalar(rec$cluster)),
      login_node = ksl_clean_scalar(rec$login_node), ssh_user = "root")
  }
  list(clusters = found)
}

# ---------------------------------------------------------------------------
# Merge engine
# ---------------------------------------------------------------------------

ksl_read_ipmi <- function(hostname) {
  f <- file.path(KSL_IPMI_DIR, paste0(hostname, ".json"))
  if (!file.exists(f)) return(NULL)
  tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
}

ksl_read_ssh <- function(hostname) {
  f <- file.path(KSL_SSH_DIR, paste0(hostname, ".json"))
  if (!file.exists(f)) return(NULL)
  tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
}

ksl_read_slurm <- function(hostname) {
  files <- list.files(KSL_SLURM_DIR, pattern = "slurm\\.json$", recursive = TRUE,
                      full.names = TRUE)
  candidates <- unique(c(hostname, ksl_slurm_name(hostname), ksl_legacy_name(hostname)))
  for (f in files) {
    cluster <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
    if (is.null(cluster) || is.null(cluster$scontrol$stdout)) next
    # scontrol separates node records with a blank line. Splitting on a bare
    # look-ahead caused R's regex engine to consume the leading "N", turning
    # every NodeName into "odeName" and preventing all inventory matches.
    blocks <- strsplit(cluster$scontrol$stdout, "\\n[[:space:]]*\\n", perl = TRUE)[[1]]
    for (block in blocks) {
      name <- ksl_first_match("NodeName=([^[:space:]]+)", block, "")
      if (!name %in% candidates) next
      state <- ksl_first_match("State=([^[:space:]]+)", block, "UNKNOWN")
      reason <- ksl_first_match("Reason=([^\\n]+)", block, "")
      return(list(state = "collected", status = "ok", node_state = state,
                  reason = reason, cluster = cluster$cluster,
                  collected_at = cluster$collected_at, raw = block))
    }
  }
  NULL
}

ksl_slurm_field <- function(name, block, default = "") {
  ksl_first_match(paste0("(?:^|[[:space:]])", name, "=([^[:space:]]+)"), block, default)
}

ksl_slurm_display_state <- function(state) {
  state <- toupper(ksl_clean_scalar(state, "UNKNOWN"))
  sub("[+~-].*$", "", state)
}

# Read every cluster snapshot once and index all nodes/jobs. The previous
# implementation reparsed multi-megabyte scontrol output for every inventory
# row, making each merge and therefore each drawer update unnecessarily slow.
ksl_build_slurm_index <- function() {
  files <- list.files(KSL_SLURM_DIR, pattern = "slurm\\.json$", recursive = TRUE,
                      full.names = TRUE)
  index <- list()
  for (f in files) {
    cluster <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE), error = function(e) NULL)
    if (is.null(cluster) || is.null(cluster$scontrol$stdout)) next
    jobs_by_node <- list()
    if (!is.null(cluster$squeue$stdout) && nzchar(cluster$squeue$stdout)) {
      for (line in strsplit(cluster$squeue$stdout, "\n", fixed = TRUE)[[1]]) {
        fields <- strsplit(line, "|", fixed = TRUE)[[1]]
        if (length(fields) == 12 && nzchar(fields[12])) {
          job <- list(job_id = fields[1], user = fields[2], account = fields[3],
                      name = fields[4], state = fields[5], runtime = fields[6],
                      time_limit = fields[7], time_left = fields[8],
                      cpus = suppressWarnings(as.integer(fields[9])),
                      partition = fields[10], gres = fields[11])
          node_name <- fields[12]
        } else if (length(fields) == 10 && nzchar(fields[10])) {
          # Backward compatibility with snapshots collected before dynamic
          # Slurm reservation limits were added.
          job <- list(job_id = fields[1], user = fields[2], account = fields[3],
                      name = fields[4], state = fields[5], runtime = fields[6],
                      cpus = suppressWarnings(as.integer(fields[7])),
                      partition = fields[8], gres = fields[9])
          node_name <- fields[10]
        } else next
        jobs_by_node[[node_name]] <- c(jobs_by_node[[node_name]], list(job))
      }
    }
    blocks <- strsplit(cluster$scontrol$stdout, "\\n[[:space:]]*\\n", perl = TRUE)[[1]]
    for (block in blocks) {
      name <- ksl_first_match("NodeName=([^[:space:]]+)", block, "")
      if (!nzchar(name)) next
      state <- ksl_slurm_field("State", block, "UNKNOWN")
      gres <- ksl_slurm_field("Gres", block, "")
      gpu_total <- suppressWarnings(as.integer(ksl_first_match("gpu:([0-9]+)", gres, NA_character_)))
      alloc_tres <- ksl_slurm_field("AllocTRES", block, "")
      gpu_allocated <- suppressWarnings(as.integer(ksl_first_match("gres/gpu=([0-9]+)", alloc_tres, NA_character_)))
      jobs <- jobs_by_node[[name]]
      users <- if (length(jobs)) unique(vapply(jobs, function(j) j$user, "")) else character(0)
      state_parts <- strsplit(state, "[+~-]", perl = TRUE)[[1]]
      state_flags <- if (length(state_parts) > 1) state_parts[-1] else character(0)
      # DYNAMIC_NORM is node-registration metadata, not an operational state.
      # Keep meaningful flags for diagnostics but present IDLE+DYNAMIC_NORM as IDLE.
      state_flags <- state_flags[!state_flags %in% c("DYNAMIC_NORM")]
      display_state <- ksl_slurm_display_state(state)
      reason <- ksl_first_match("Reason=([^\n]+)", block, "")
      reason_set_by <- ksl_first_match("\\[([^@]+)@[^]]+\\]", reason, "")
      reason_set_at <- ksl_first_match("\\[[^@]+@([^]]+)\\]", reason, "")
      rec <- list(state = "collected", status = "ok", node_state = display_state,
                  state_raw = state, state_base = display_state,
                  state_flags = state_flags, reason = reason,
                  reason_set_by = reason_set_by, reason_set_at = reason_set_at,
                  safe_for_maintenance = grepl("DRAIN", state) && length(jobs) == 0,
                  cluster = cluster$cluster, collected_at = cluster$collected_at,
                  cpu_allocated = suppressWarnings(as.integer(ksl_slurm_field("CPUAlloc", block, NA_character_))),
                  cpu_total = suppressWarnings(as.integer(ksl_slurm_field("CPUTot", block, NA_character_))),
                  cpu_load = suppressWarnings(as.numeric(ksl_slurm_field("CPULoad", block, NA_character_))),
                  memory_allocated_mb = suppressWarnings(as.numeric(ksl_slurm_field("AllocMem", block, NA_character_))),
                  memory_total_mb = suppressWarnings(as.numeric(ksl_slurm_field("RealMemory", block, NA_character_))),
                  memory_free_mb = suppressWarnings(as.numeric(ksl_slurm_field("FreeMem", block, NA_character_))),
                  gres = gres, gpu_total = gpu_total, gpu_allocated = gpu_allocated,
                  partitions = strsplit(ksl_slurm_field("Partitions", block, ""), ",", fixed = TRUE)[[1]],
                  slurm_version = ksl_slurm_field("Version", block, ""),
                  boot_time = ksl_slurm_field("BootTime", block, ""),
                  slurmd_start_time = ksl_slurm_field("SlurmdStartTime", block, ""),
                  active_jobs = length(jobs), users = users, jobs = jobs, raw = block)
      for (key in unique(c(name, ksl_legacy_name(name), ksl_slurm_name(name)))) index[[key]] <- rec
    }
  }
  index
}

#' Merge per-source node data into one node record and write to /etc/ksl-hpc-ops/collection/nodes.
ksl_merge_collection <- function() {
  ksl_ensure_collection_dirs()
  ksl_write_source_state("merge", "running", message = "merging sources")

  racks <- ksl_read_inventory()
  if (is.null(racks)) return(invisible(NULL))
  slurm_index <- ksl_build_slurm_index()

  all_nodes <- list()
  for (i in seq_len(nrow(racks))) {
    hostname <- ksl_clean_scalar(racks$hostname[i])
    if (!nzchar(hostname)) next

    ipmi <- ksl_read_ipmi(hostname)
    ssh <- ksl_read_ssh(hostname)
    slurm <- slurm_index[[hostname]]

    # Start from rack inventory fields.
    merged <- list(
      hostname = hostname,
      rack = if ("rack" %in% names(racks)) ksl_clean_scalar(racks$rack[i]) else "",
      ru = if ("ru" %in% names(racks)) ksl_clean_scalar(racks$ru[i]) else "",
      type = if ("type" %in% names(racks)) toupper(ksl_clean_scalar(racks$type[i])) else "",
      cluster = if ("cluster" %in% names(racks)) ksl_clean_scalar(racks$cluster[i]) else "",
      high_bw = if ("high_bw" %in% names(racks)) ksl_clean_scalar(racks$high_bw[i]) else "",
      low_bw = if ("low_bw" %in% names(racks)) ksl_clean_scalar(racks$low_bw[i]) else "",
      bmc_ip = if ("bmc_ip" %in% names(racks)) ksl_clean_scalar(racks$bmc_ip[i]) else "",
      bmc_user = if ("bmc_user" %in% names(racks)) ksl_clean_scalar(racks$bmc_user[i]) else "",
      power = "unknown",
      ssh_status = "not_attempted_power_unknown",
      sources = list(
        ipmi = list(state = "missing"),
        ssh = list(state = "missing", status = "not_attempted_power_unknown"),
        slurm = list(state = if (length(ksl_load_clusters()$clusters) == 0) "not_configured" else "missing")
      )
    )

    # IPMI layer (authoritative for power state).
    if (!is.null(ipmi) && !is.null(ipmi$state)) {
      merged$sources$ipmi <- list(
        state = ksl_record_state(ipmi, ksl_source_max_age("ipmi")),
        bmc_check = ipmi$bmc_check,
        bmc_ip = ipmi$bmc_ip,
        bmc_user = ipmi$bmc_user,
        power = ipmi$power,
        collected_at = ipmi$collected_at
      )
      if (!is.null(ipmi$power)) merged$power <- ipmi$power
      if (!is.null(ipmi$bmc_check)) merged$bmc_check <- ipmi$bmc_check
      if (!is.null(ipmi$bmc_ip) && nzchar(ipmi$bmc_ip)) {
        merged$ipmi_ip <- ipmi$bmc_ip
        merged$bmc_ip <- ipmi$bmc_ip
      }
      if (!is.null(ipmi$bmc_user) && nzchar(ipmi$bmc_user)) merged$bmc_user <- ipmi$bmc_user
      if (!is.null(ipmi$temperatures)) merged$temperatures <- ipmi$temperatures
      if (!is.null(ipmi$sdr)) merged$sdr <- ipmi$sdr
      if (!is.null(ipmi$sensors)) merged$sensors <- ipmi$sensors
      if (!is.null(ipmi$fru)) merged$fru <- ipmi$fru
      if (!is.null(ipmi$sel)) merged$sel <- ipmi$sel
      if (!is.null(ipmi$mc_info)) merged$mc_info <- ipmi$mc_info
    }

    # SSH layer.
    if (!is.null(ssh) && !is.null(ssh$state)) {
      merged$sources$ssh <- list(
        state = ksl_record_state(ssh, ksl_source_max_age("ssh")),
        status = ssh$ssh_status,
        os = if (!is.null(ssh$os)) ssh$os else list(),
        hardware = if (!is.null(ssh$hardware)) ssh$hardware else list(),
        gpu = if (!is.null(ssh$gpu)) ssh$gpu else list(),
        collected_at = ssh$collected_at
      )
      merged$ssh_status <- ssh$ssh_status
      if (!is.null(ssh$os) && length(ssh$os) > 0) merged$os <- ssh$os
      if (!is.null(ssh$hardware) && length(ssh$hardware) > 0) merged$hardware <- ssh$hardware
      if (!is.null(ssh$node_telemetry$raw)) {
        detail_hw <- ksl_parse_node_detail(ssh$node_telemetry$raw)
        if (is.null(merged$hardware)) merged$hardware <- list()
        for (field in names(detail_hw)) if (nzchar(detail_hw[[field]])) merged$hardware[[field]] <- detail_hw[[field]]
      }
      if (!is.null(ssh$gpu) && isTRUE(ssh$gpu$present)) merged$gpu <- ssh$gpu
      if (!is.null(ssh$node_telemetry)) merged$node_telemetry <- ssh$node_telemetry
    }

    # Slurm layer (placeholder; real parser will fold cluster data by hostname).
    if (!is.null(slurm) && !is.null(slurm$state)) {
      merged$sources$slurm <- list(state = ksl_record_state(slurm, ksl_source_max_age("slurm")), data = slurm,
                                   collected_at = slurm$collected_at)
      if (!is.null(slurm$cluster) && nzchar(ksl_clean_scalar(slurm$cluster))) {
        merged$cluster <- ksl_clean_scalar(slurm$cluster)
      }
    }

    # Normalized frontend contract.  Keep the raw independent source records
    # above, while exposing the established bmc/ssh/slurm/modes shape expected
    # by Rack View and Node Viewer.
    merged$node <- hostname
    merged$collected_at <- ksl_timestamp()
    merged$bmc <- list(
      status = if (identical(merged$sources$ipmi$state, "collected")) "ok" else merged$sources$ipmi$state,
      power_state = merged$power,
      bmc_ip = merged$bmc_ip,
      collected_at = merged$sources$ipmi$collected_at
    )
    if (!is.null(merged$sensors$temperatures)) {
      merged$bmc$temperatures <- lapply(merged$sensors$temperatures, function(t) {
        list(name = t$name, value_c = t$value)
      })
    }
    if (!is.null(merged$sensors)) merged$bmc$sensors <- merged$sensors
    if (!is.null(merged$sdr)) merged$bmc$sdr <- merged$sdr
    if (!is.null(merged$sdr)) {
      merged$bmc$fans <- if (!is.null(merged$sdr$fans)) merged$sdr$fans
        else ksl_ipmi_fans(ksl_clean_scalar(merged$sdr$raw))
    }
    if (!is.null(merged$fru)) merged$bmc$fru <- merged$fru
    if (!is.null(merged$sel)) merged$bmc$sel <- merged$sel
    if (!is.null(merged$mc_info)) merged$bmc$mc_info <- merged$mc_info
    if (!is.null(merged$sel)) merged$sel <- merged$sel
    merged$ssh <- list(
      state = merged$sources$ssh$state,
      status = merged$ssh_status,
      collected_at = merged$sources$ssh$collected_at
    )
    merged$slurm <- list(
      state = if (!is.null(slurm$node_state)) slurm$node_state else "UNKNOWN",
      state_base = slurm$state_base,
      state_flags = slurm$state_flags,
      status = if (!is.null(slurm$status)) slurm$status else merged$sources$slurm$state,
      reason = if (!is.null(slurm$reason)) slurm$reason else NULL,
      reason_set_by = slurm$reason_set_by, reason_set_at = slurm$reason_set_at,
      safe_for_maintenance = slurm$safe_for_maintenance,
      partitions = slurm$partitions,
      cpu_allocated = slurm$cpu_allocated, cpu_total = slurm$cpu_total,
      cpu_load = slurm$cpu_load,
      memory_allocated_mb = slurm$memory_allocated_mb,
      memory_total_mb = slurm$memory_total_mb,
      memory_free_mb = slurm$memory_free_mb,
      gres = slurm$gres, gpu_total = slurm$gpu_total,
      gpu_allocated = slurm$gpu_allocated,
      active_jobs = slurm$active_jobs, users = slurm$users,
      slurm_version = slurm$slurm_version,
      boot_time = slurm$boot_time, slurmd_start_time = slurm$slurmd_start_time,
      collected_at = slurm$collected_at,
      source_state = merged$sources$slurm$state)
    merged$jobs <- if (!is.null(slurm$jobs)) slurm$jobs else list()
    merged$health <- list(state = if (identical(merged$power, "off")) "OFF"
      else if (identical(merged$power, "bmc_unreachable")) "BMC UNAVAILABLE"
      else if (identical(merged$power, "on") && !identical(merged$ssh_status, "reachable")) "SSH UNAVAILABLE"
      else if (identical(merged$power, "on")) "HEALTHY" else "UNKNOWN")
    power_mode_status <- if (identical(merged$power, "bmc_unreachable")) "bmc_unreachable"
      else if (merged$power %in% c("on", "off")) "ok" else "not_collected"
    merged$modes <- list(
      power_state = list(value = NULL, status = power_mode_status,
                         label = merged$power, source = "ipmi",
                         collected_at = merged$sources$ipmi$collected_at),
      health = list(value = NULL, status = if (merged$health$state == "UNKNOWN") "not_collected" else "ok",
                    label = merged$health$state, source = "merged"),
      slurm = list(value = NULL, status = if (merged$sources$slurm$state == "collected") "ok" else "not_collected",
                   label = merged$slurm$state, source = "slurm")
    )
    if (!is.null(merged$fru)) {
      if (is.null(merged$hardware)) merged$hardware <- list()
      merged$hardware$model <- merged$fru$product_name
    }
    if (!is.null(ssh$os)) merged$os <- ssh$os
    if (!is.null(ssh$filesystems)) merged$filesystems <- ssh$filesystems
    if (!is.null(ssh$gpu)) {
      devices <- if (!is.null(ssh$gpu$gpus)) ssh$gpu$gpus else list()
      merged$gpu <- list(status = if (isTRUE(ssh$gpu$present)) "ok" else "not_applicable",
                         count = length(devices),
                         model = if (length(devices)) devices[[1]]$name else NULL,
                         driver_version = ssh$gpu$driver_version,
                         cuda_version = ssh$gpu$cuda_version,
                         devices = devices)
      merged$has_gpu <- isTRUE(ssh$gpu$present)
    }

    # Live rack-mode metrics. These are built only from the source snapshots
    # collected above; unavailable values remain explicit rather than zero.
    metric_mode <- function(value, unit, source, collected_at, status = "ok") {
      valid <- length(value) == 1 && is.numeric(value) && !is.na(value) && is.finite(value)
      if (!valid) return(list(value = NULL, status = "not_collected", label = "", source = source,
                              collected_at = collected_at))
      list(value = value, status = status,
           label = sprintf("%g %s", round(value, 1), unit), source = source,
           collected_at = collected_at)
    }
    ipmi_at <- merged$sources$ipmi$collected_at
    ssh_at <- merged$sources$ssh$collected_at
    metric_number <- function(x) suppressWarnings(as.numeric(gsub("[^0-9.-]", "", as.character(x)[1])))
    temps <- if (!is.null(merged$sensors$temperatures)) merged$sensors$temperatures else list()
    temp_values <- if (length(temps)) suppressWarnings(vapply(temps, function(x) as.numeric(x$value), 0)) else numeric(0)
    temp_names <- if (length(temps)) tolower(vapply(temps, function(x) ksl_clean_scalar(x$name), "")) else character(0)
    pick_temp <- function(pattern) {
      hit <- which(grepl(pattern, temp_names) & is.finite(temp_values))
      if (length(hit)) temp_values[hit[1]] else NA_real_
    }
    inlet_temp <- pick_temp("inlet")
    if (is.na(inlet_temp)) inlet_temp <- pick_temp("exhaust|ambient")
    if (is.na(inlet_temp) && any(is.finite(temp_values))) inlet_temp <- max(temp_values[is.finite(temp_values)])
    cpu_hits <- which(grepl("cpu|processor", temp_names) & is.finite(temp_values))
    if (!length(cpu_hits)) {
      # Dell servers commonly expose CPU package sensors simply as "Temp".
      # Exclude environmental/GPU/VR/PDB readings before using that fallback.
      cpu_hits <- which(grepl("^temp(?:[[:space:]][0-9]+)?$", temp_names) &
                          !grepl("inlet|exhaust|ambient|gpu|pdb|vr", temp_names) &
                          is.finite(temp_values))
    }
    cpu_temp_max <- if (length(cpu_hits)) max(temp_values[cpu_hits]) else NA_real_
    sdr_raw <- if (!is.null(merged$sdr$raw)) merged$sdr$raw else ""
    power_txt <- ksl_first_match("(?i)(?:Pwr Consumption|Power|Watts)[^\\n|]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:Watts|W)", sdr_raw, "")
    server_power <- suppressWarnings(as.numeric(power_txt))
    cpu_txt <- ksl_first_match("(?im)^CPU Usage[^\\n|]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:percent|%)", sdr_raw, "")
    cpu_pct <- suppressWarnings(as.numeric(cpu_txt))
    mem_txt <- ksl_first_match("(?im)^MEM Usage[^\\n|]*\\|[[:space:]]*([0-9.]+)[[:space:]]*(?:percent|%)", sdr_raw, "")
    mem_pct <- suppressWarnings(as.numeric(mem_txt))
    gpu_devices <- if (!is.null(merged$gpu$devices)) merged$gpu$devices else list()
    gpu_util <- if (length(gpu_devices)) {
      values <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$utilization_pct), 0))
      if (any(is.finite(values))) mean(values[is.finite(values)]) else NA_real_
    } else NA_real_
    merged$bmc$inlet_temp_c <- if (is.finite(inlet_temp)) list(value = inlet_temp, status = "ok", unit = "C") else list(status = "not_collected")
    merged$bmc$cpu_temp_max_c <- if (is.finite(cpu_temp_max)) list(value = cpu_temp_max, status = "ok", unit = "C") else list(status = "not_collected")
    merged$bmc$power_w <- if (is.finite(server_power)) list(value = server_power, status = "ok", unit = "W") else list(status = "not_collected")
    if (is.null(merged$os)) merged$os <- list()
    merged$os$cpu_pct <- if (is.finite(cpu_pct)) list(value = cpu_pct, status = "ok", unit = "percent") else list(status = "not_collected")
    merged$os$memory_pct <- if (is.finite(mem_pct)) list(value = mem_pct, status = "ok", unit = "percent") else list(status = "not_collected")
    hw_total <- metric_number(merged$hardware$memory_mb$total)
    hw_available_raw <- metric_number(merged$hardware$memory_mb$free)
    # Snapshots produced before the parser fix stored `used` in the legacy
    # `free` key. Convert them during merge; new snapshots mark it explicitly.
    hw_available <- if (identical(merged$hardware$memory_mb$kind, "available")) hw_available_raw
      else if (is.finite(hw_total) && is.finite(hw_available_raw)) max(0, hw_total - hw_available_raw)
      else NA_real_
    hw_cores <- metric_number(merged$hardware$cpu_cores)
    load_fields <- strsplit(ksl_clean_scalar(merged$hardware$loadavg), "[[:space:]]+")[[1]]
    load_values <- suppressWarnings(as.numeric(head(load_fields, 3)))
    merged$os$memory_total_mb <- if (is.finite(hw_total)) list(value = hw_total, status = "ok", unit = "MB") else list(status = "not_collected")
    merged$os$memory_available_mb <- if (is.finite(hw_available)) list(value = hw_available, status = "ok", unit = "MB") else list(status = "not_collected")
    merged$os$ncpu <- if (is.finite(hw_cores)) list(value = hw_cores, status = "ok") else list(status = "not_collected")
    for (idx in seq_len(3)) {
      key <- c("load_1", "load_5", "load_15")[idx]
      merged$os[[key]] <- if (length(load_values) >= idx && is.finite(load_values[idx]))
        list(value = load_values[idx], status = "ok") else list(status = "not_collected")
    }
    if (length(gpu_devices)) {
      merged$gpu$utilization_pct <- gpu_util
      gpu_u <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$utilization_pct), 0))
      merged$gpu$utilization_max_pct <- if (any(is.finite(gpu_u))) max(gpu_u[is.finite(gpu_u)]) else NULL
      gpu_t <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$temperature_c), 0))
      merged$gpu$temperature_max_c <- if (any(is.finite(gpu_t))) max(gpu_t[is.finite(gpu_t)]) else NULL
      gpu_p <- suppressWarnings(vapply(gpu_devices, function(x) metric_number(x$power_w), 0))
      merged$gpu$power_total_w <- if (any(is.finite(gpu_p))) sum(gpu_p[is.finite(gpu_p)]) else NULL
    }
    merged$modes$temperature <- metric_mode(inlet_temp, "C", "ipmi_sdr", ipmi_at)
    merged$modes$power <- metric_mode(server_power, "W", "ipmi_sdr", ipmi_at)
    merged$modes$gpu <- if (isTRUE(merged$has_gpu)) metric_mode(gpu_util, "%", "nvidia-smi", ssh_at)
      else list(value = NULL, status = "not_applicable", label = "CPU NODE", source = "inventory", collected_at = ssh_at)
    merged$modes$cpu <- metric_mode(cpu_pct, "%", "ipmi_sdr", ipmi_at)
    if (identical(merged$power, "off")) {
      for (mode_name in c("temperature", "power", "cpu", "gpu")) {
        merged$modes[[mode_name]] <- list(value = NULL, status = "off", label = "OFF",
                                          source = "ipmi", collected_at = ipmi_at)
      }
    }

    all_nodes[[hostname]] <- merged
    node_file <- file.path(KSL_NODES_DIR, paste0(hostname, ".json"))
    ksl_write_json_atomic(merged, node_file)
  }

  # Write the full merged snapshot.
  ksl_write_json_atomic(list(
    nodes = all_nodes,
    generated_at = ksl_timestamp(),
    meta = list(node_count = length(all_nodes), generated_at = ksl_timestamp())
  ), file.path(KSL_MERGED_DIR, "all.json"))

  ksl_write_source_state("merge", "done", nodes = length(all_nodes), message = "complete")
  ksl_update_inventory_facts(racks, all_nodes)
  invisible(NULL)
}

# Persist only durable discovery facts back into the inventory. Runtime health,
# power and telemetry remain in the collection cache. This makes a fast
# IPMI/Slurm pass immediately useful to later runs and to inventory exports.
ksl_update_inventory_facts <- function(racks, nodes, path = KSL_RACKS_PATH) {
  if (is.null(racks) || nrow(racks) == 0 || !length(nodes)) return(invisible(FALSE))
  inventory_lock <- paste0(path, ".update.lock")
  if (!dir.create(inventory_lock, showWarnings = FALSE)) return(invisible(FALSE))
  on.exit(unlink(inventory_lock, recursive = TRUE), add = TRUE)
  # Re-read the on-disk CSV without normalization so syncing two discovered
  # columns does not lowercase types or rewrite any user-maintained fields.
  disk <- tryCatch(read.csv(path, stringsAsFactors = FALSE, colClasses = "character",
                            check.names = FALSE), error = function(e) NULL)
  if (is.null(disk) || nrow(disk) == 0) return(invisible(FALSE))
  if (!"hostname" %in% names(disk) && "device" %in% names(disk)) disk$hostname <- disk$device
  racks <- disk
  for (column in c("cluster", "bmc_check")) {
    if (!column %in% names(racks)) racks[[column]] <- ""
  }
  for (i in seq_len(nrow(racks))) {
    hostname <- ksl_clean_scalar(racks$hostname[i])
    node <- nodes[[hostname]]
    if (is.null(node)) next
    check <- ksl_clean_scalar(node$bmc_check)
    cluster <- ksl_clean_scalar(node$cluster)
    if (nzchar(check)) racks$bmc_check[i] <- check
    if (nzchar(cluster)) racks$cluster[i] <- cluster
  }
  tmp <- tempfile(pattern = ".racks.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.csv(racks, tmp, row.names = FALSE, na = "", quote = FALSE)
  if (!file.rename(tmp, path)) stop("cannot atomically update inventory: ", path)
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# High-level dispatcher
# ---------------------------------------------------------------------------

#' Dispatch the three independent collectors and then merge.
#'
#' Always runs in the required order: IPMI first, SSH for powered-on nodes,
#' Slurm independently.
#'
#' @param sources  character vector with any of c("ipmi", "ssh", "slurm");
#'                 if NULL, all three are attempted.
#' @param force    if TRUE, recollect even when a source is fresh.
ksl_collect_all <- function(sources = NULL, force = FALSE) {
  ksl_ensure_collection_dirs()
  lock_dir <- file.path(KSL_COLLECTION_DIR, ".collect.lock")
  if (!dir.create(lock_dir, showWarnings = FALSE)) {
    owner_file <- file.path(lock_dir, "pid")
    owner <- suppressWarnings(as.integer(if (file.exists(owner_file))
      readLines(owner_file, warn = FALSE, n = 1) else NA_character_))
    owner_alive <- !is.na(owner) && file.exists(file.path("/proc", as.character(owner)))
    info <- file.info(lock_dir)
    age <- suppressWarnings(as.numeric(difftime(Sys.time(), info$mtime, units = "hours")))
    if (!owner_alive || (!is.na(age) && age > 6)) {
      unlink(lock_dir, recursive = TRUE)
      if (!dir.create(lock_dir, showWarnings = FALSE)) stop("collection already running")
    } else {
      stop("collection already running")
    }
  }
  writeLines(as.character(Sys.getpid()), file.path(lock_dir, "pid"))
  on.exit(unlink(lock_dir, recursive = TRUE), add = TRUE)
  if (is.null(sources)) sources <- c("ipmi", "ssh", "slurm")

  racks <- ksl_read_inventory()
  clusters <- ksl_load_clusters()
  if (is.null(clusters$clusters) || length(clusters$clusters) == 0) {
    clusters <- ksl_slurm_clusters_from_cache()
  }

  # IPMI is the authority for power state; requesting SSH implicitly requires
  # a fresh IPMI discovery pass even when the caller says "ssh-only".
  need_ipmi <- "ipmi" %in% sources || "ssh" %in% sources
  if (need_ipmi) {
    if (force || ksl_source_stale("ipmi", ksl_source_max_age("ipmi"))) {
      ksl_collect_ipmi(racks)
    }
  }

  # SSH only for powered-on nodes.
  if ("ssh" %in% sources) {
    if (force || ksl_source_stale("ssh", ksl_source_max_age("ssh"))) {
      ksl_collect_ssh(racks)
    }
  }

  # Slurm, independent.
  if ("slurm" %in% sources) {
    if (force || ksl_source_stale("slurm", ksl_source_max_age("slurm"))) {
      ksl_collect_slurm(clusters)
    }
  }

  ksl_merge_collection()
}
