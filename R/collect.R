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

KSL_COLLECTION_DIR <- "/etc/ksl-hpc-ops/collection"
KSL_STATE_DIR <- file.path(KSL_COLLECTION_DIR, "state")
KSL_IPMI_DIR <- file.path(KSL_COLLECTION_DIR, "ipmi")
KSL_SSH_DIR <- file.path(KSL_COLLECTION_DIR, "ssh")
KSL_SLURM_DIR <- file.path(KSL_COLLECTION_DIR, "slurm")
KSL_NODES_DIR <- file.path(KSL_COLLECTION_DIR, "nodes")
KSL_MERGED_DIR <- file.path(KSL_COLLECTION_DIR, "merged")
KSL_OOB_HOST <- Sys.getenv("KSL_XCAT_HOST", "hpcmgmt1")
KSL_RACKS_PATH <- Sys.getenv("KSL_RACKS", "/opt/ksl-hpc-ops/config/racks.csv")
KSL_BMC_CREDS <- Sys.getenv("KSL_BMC_CREDS", "/etc/ksl-hpc/bmc_creds.json")

KSL_STALE_SECONDS <- 300

# ---------------------------------------------------------------------------
# Directory helpers
# ---------------------------------------------------------------------------

ksl_ensure_collection_dirs <- function() {
  for (d in c(KSL_COLLECTION_DIR, KSL_STATE_DIR, KSL_IPMI_DIR, KSL_SSH_DIR,
               KSL_SLURM_DIR, KSL_NODES_DIR, KSL_MERGED_DIR)) {
    dir.create(d, showWarnings = FALSE, recursive = TRUE)
  }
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
    updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S")
  )
  write(jsonlite::toJSON(status, auto_unbox = TRUE, pretty = TRUE), path)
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
  if (!st$state %in% c("done", "collected")) return(TRUE)
  if (is.null(st$updated_at)) return(TRUE)
  age <- as.numeric(difftime(Sys.time(), as.POSIXct(st$updated_at, tz = "UTC"), units = "secs"))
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

ksl_inventory_servers <- function(df) {
  if (is.null(df)) return(character(0))
  type <- if ("type" %in% names(df)) tolower(df$type) else ""
  # Keep compute/headnode/SMP/GPU.  Infra/PDUs/switches are not node-SSH targets.
  keep <- type %in% c("cpu", "gpu", "smp", "headnode") |
          grepl("^(comp|smp|gpu|cgpu|aisc|aiscii|gput|dgxt|cradle|nautilus)",
                df$hostname, ignore.case = TRUE)
  df[keep, , drop = FALSE]
}

# ---------------------------------------------------------------------------
# BMC credentials
# ---------------------------------------------------------------------------

ksl_bmc_creds <- function() {
  if (!file.exists(KSL_BMC_CREDS)) {
    return(list(username = "root", password = "",
                fallback_user = "root", fallback_password = ""))
  }
  creds <- tryCatch(jsonlite::fromJSON(KSL_BMC_CREDS, simplifyVector = FALSE),
                    error = function(e) list(username = "root", password = ""))
  if (is.null(creds$username) || !nzchar(creds$username)) creds$username <- "root"
  if (is.null(creds$fallback_user) || !nzchar(creds$fallback_user)) {
    creds$fallback_user <- "root"
  }
  if (is.null(creds$fallback_password)) creds$fallback_password <- ""
  creds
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

ksl_ipmi_cmd <- function(bmc_ip, user, pass, subcmd, extra = "") {
  if (!nzchar(pass)) return("")
  # -C 17 is required by modern Dell iDRAC RMCP+.
  sprintf("IPMI_PASSWORD=%s /usr/bin/ipmitool -I lanplus -H %s -U %s -E -N 10 -R 2 -C 17 %s %s",
          shQuote(pass), bmc_ip, shQuote(user), extra, subcmd)
}

ksl_collect_ipmi <- function(racks = NULL, host = KSL_OOB_HOST, user = "root",
                             keyfile = NULL) {
  ksl_ensure_collection_dirs()
  ksl_write_source_state("ipmi", "running", current = 0, total = 0,
                         message = "connecting to OOB host")

  session <- connect_oob(host = host, user = user, keyfile = keyfile)
  on.exit(disconnect_remote(session))
  if (is.null(session)) {
    ksl_write_source_state("ipmi", "failed", message = "cannot connect to OOB host")
    return(invisible(NULL))
  }

  creds <- ksl_bmc_creds()
  if (!nzchar(creds$password)) {
    ksl_write_source_state("ipmi", "failed", message = "no BMC password configured")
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

  for (i in seq_len(total)) {
    hostname <- trimws(as.character(servers$hostname[i]))
    if (!nzchar(hostname)) next

    ksl_write_source_state("ipmi", "running", current = i, total = total,
                           nodes = 0, message = sprintf("checking %s", hostname))

    rec <- list(
      hostname = hostname,
      bmc_ip = "",
      bmc_user = creds$username,
      power = "unknown",
      collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S"),
      state = "unknown"
    )

    bmc_ip <- if ("bmc_ip" %in% names(servers)) trimws(servers$bmc_ip[i]) else ""
    low_bw <- if ("low_bw" %in% names(servers)) trimws(servers$low_bw[i]) else ""
    if (!nzchar(low_bw)) low_bw <- ksl_legacy_name(hostname)
    if (!nzchar(bmc_ip)) bmc_ip <- ksl_resolve_bmc_ip(hostname, low_bw)

    rec$bmc_ip <- bmc_ip

    if (!nzchar(bmc_ip)) {
      rec$power <- "bmc_unreachable"
      rec$state <- "missing_bmc"
      rec$bmc_check <- "NO BMC IP"
      unreachable_count <- unreachable_count + 1
    } else {
      power_cmd <- ksl_ipmi_cmd(bmc_ip, creds$username, creds$password,
                                "chassis power status")
      res <- exec_remote(session, power_cmd)
      rec$power <- ksl_ipmi_power_state(res$stdout, res$stderr)
      rec$power_status <- rec$power
      rec$raw_stdout <- res$stdout
      rec$raw_stderr <- res$stderr

      if (rec$power == "on") {
        on_count <- on_count + 1
        rec$state <- "collected"
        rec$bmc_check <- "lanplus"
        # Collect additional IPMI telemetry only when the OS is off is still useful,
        # but some extra commands can fail on unreachable BMCs.  Run them for on/off.
        rec$sdr <- ksl_ipmi_sdr(session, bmc_ip, creds)
        rec$sensors <- ksl_ipmi_sensors(session, bmc_ip, creds)
        rec$fru <- ksl_ipmi_fru(session, bmc_ip, creds)
        rec$sel <- ksl_ipmi_sel(session, bmc_ip, creds)
        rec$mc_info <- ksl_ipmi_mc_info(session, bmc_ip, creds)
      } else if (rec$power == "off") {
        off_count <- off_count + 1
        rec$state <- "collected"
        rec$bmc_check <- "lanplus"
        rec$sdr <- ksl_ipmi_sdr(session, bmc_ip, creds)
        rec$sensors <- ksl_ipmi_sensors(session, bmc_ip, creds)
        rec$fru <- ksl_ipmi_fru(session, bmc_ip, creds)
        rec$sel <- ksl_ipmi_sel(session, bmc_ip, creds)
        rec$mc_info <- ksl_ipmi_mc_info(session, bmc_ip, creds)
      } else {
        rec$state <- "failed"
        rec$bmc_check <- rec$power
        if (rec$power == "bmc_unreachable") unreachable_count <- unreachable_count + 1
      }
    }

    ipmi_file <- file.path(KSL_IPMI_DIR, paste0(hostname, ".json"))
    write(jsonlite::toJSON(rec, auto_unbox = TRUE, pretty = TRUE), ipmi_file)
  }

  ksl_write_source_state("ipmi", "done", current = total, total = total,
                         nodes = on_count,
                         message = sprintf("%d on, %d off, %d bmc_unreachable",
                                           on_count, off_count, unreachable_count))
  invisible(NULL)
}

ksl_ipmi_sdr <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip) || !nzchar(creds$password)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$username, creds$password, "sdr list"))
  list(status = res$status, summary = ksl_ipmi_sensor_summary(res$stdout), raw = res$stdout)
}

ksl_ipmi_sensors <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip) || !nzchar(creds$password)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$username, creds$password, "sensor list"))
  list(status = res$status, raw = res$stdout,
       temperatures = ksl_ipmi_temperatures(res$stdout))
}

ksl_ipmi_fru <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip) || !nzchar(creds$password)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$username, creds$password, "fru print 0"))
  list(status = res$status, raw = res$stdout,
       product_name = ksl_first_match("Product Name\\s*:\\s*(.+)", res$stdout, ""))
}

ksl_ipmi_sel <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip) || !nzchar(creds$password)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$username, creds$password, "sel elist"))
  list(status = res$status, raw = res$stdout,
       count = length(grep("\\|", unlist(strsplit(res$stdout, "\\n")))))
}

ksl_ipmi_mc_info <- function(session, bmc_ip, creds) {
  if (!nzchar(bmc_ip) || !nzchar(creds$password)) return(list())
  res <- exec_remote(session, ksl_ipmi_cmd(bmc_ip, creds$username, creds$password, "mc info"))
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
      val <- ksl_first_match("(\\d+(?:\\.\\d+)?)\\s*(?:degrees|C|\\(deg|\\|)", l, "")
      if (nzchar(val)) {
        name <- gsub("\\s+\\|.*$", "", l)
        name <- trimws(name)
        temps[[length(temps) + 1]] <- list(name = name, value = as.numeric(val))
      }
    }
  }
  temps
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
  if (status == 255) {
    if (grepl("no route", err)) return("unreachable")
    if (grepl("connection timed out|timeout", err)) return("timeout")
    if (grepl("connection refused", err)) return("unreachable")
    return("unreachable")
  }
  if (grepl("permission denied|authentication", err)) return("authentication_failed")
  if (grepl("host key", err)) return("host_key_error")
  if (grepl("no route|unreachable|refused", err)) return("unreachable")
  "unreachable"
}

ksl_collect_ssh <- function(racks = NULL, host = KSL_OOB_HOST, user = "root", keyfile = NULL) {
  ksl_ensure_collection_dirs()
  ksl_write_source_state("ssh", "running", current = 0, total = 0,
                         message = "connecting to OOB host")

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
  failed_count <- 0

  for (i in seq_len(total)) {
    hostname <- trimws(as.character(servers$hostname[i]))
    if (!nzchar(hostname)) next

    ksl_write_source_state("ssh", "running", current = i, total = total,
                           nodes = reachable_count, message = sprintf("checking %s", hostname))

    rec <- list(
      hostname = hostname,
      collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S"),
      state = "unknown",
      ssh_status = "unknown"
    )

    # IPMI-first: only attempt SSH if we have reason to believe the OS is on.
    ipmi <- ksl_ipmi_for_node(hostname)
    if (!is.null(ipmi) && ipmi$power != "on") {
      rec$ssh_status <- "not_attempted_powered_off"
      rec$state <- "collected"
      rec$power <- if (is.null(ipmi$power)) "unknown" else ipmi$power
      skipped_count <- skipped_count + 1
    } else {
      # Basic reachability test first (hostname command).
      cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s hostname 2>&1",
                     shQuote(hostname))
      res <- exec_remote(session, cmd)
      if (res$status == 0 && grepl("\\S", res$stdout)) {
        rec$reachable <- TRUE
        rec$ssh_status <- "reachable"
        rec$hostname_reported <- trimws(res$stdout)

        # OS release.
        os_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'cat /etc/os-release 2>/dev/null; echo ---; uptime 2>/dev/null'",
                          shQuote(hostname))
        os_res <- exec_remote(session, os_cmd)
        rec$os <- ksl_parse_os_release(os_res$stdout)
        rec$uptime <- ksl_first_match("up ([^,]+)", os_res$stdout, "")

        # CPU / memory / load.
        hw_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'nproc 2>/dev/null; echo ---; free -m 2>/dev/null; echo ---; cat /proc/loadavg 2>/dev/null'",
                          shQuote(hostname))
        hw_res <- exec_remote(session, hw_cmd)
        rec$hardware <- ksl_parse_ssh_hardware(hw_res$stdout)

        # Filesystems.
        fs_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'df -h -x tmpfs -x devtmpfs 2>/dev/null | head -20'",
                          shQuote(hostname))
        fs_res <- exec_remote(session, fs_cmd)
        rec$filesystems <- ksl_parse_filesystems(fs_res$stdout)

        # GPU data, only if nvidia-smi exists and succeeds.
        gpu_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'nvidia-smi --query-gpu=name,temperature.gpu,utilization.gpu,memory.total,memory.used --format=csv,noheader 2>/dev/null'",
                           shQuote(hostname))
        gpu_res <- exec_remote(session, gpu_cmd)
        rec$gpu <- ksl_parse_nvidia_smi(gpu_res$stdout)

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
    write(jsonlite::toJSON(rec, auto_unbox = TRUE, pretty = TRUE), ssh_file)
  }

  ksl_write_source_state("ssh", "done", current = total, total = total,
                         nodes = reachable_count,
                         message = sprintf("%d reachable, %d skipped (powered off), %d failed",
                                           reachable_count, skipped_count, failed_count))
  invisible(NULL)
}

ksl_parse_os_release <- function(txt) {
  if (!nzchar(txt)) return(list(name = "unknown", version = "unknown"))
  id <- ksl_first_match('^ID="?([^"\n]+)"?', txt, "unknown")
  version <- ksl_first_match('^VERSION_ID="?([^"\n]+)"?', txt, "unknown")
  list(name = id, version = version, raw = trimws(txt))
}

ksl_parse_ssh_hardware <- function(txt) {
  parts <- strsplit(txt, "---", fixed = TRUE)[[1]]
  cpu_cores <- tryCatch(as.integer(trimws(parts[1])), error = function(e) NA)
  free_lines <- if (length(parts) >= 2) unlist(strsplit(parts[2], "\n")) else character(0)
  load <- if (length(parts) >= 3) trimws(parts[3]) else ""
  free_txt <- paste(free_lines, collapse = "\n")
  mem_total <- tryCatch(as.integer(ksl_first_match("Mem:\\s+(\\d+)", free_txt, "")), error = function(e) NA)
  mem_free <- tryCatch(as.integer(ksl_first_match("Mem:\\s+\\d+\\s+(\\d+)", free_txt, "")), error = function(e) NA)
  list(cpu_cores = cpu_cores,
       memory_mb = list(total = if (!is.na(mem_total)) as.character(mem_total) else "",
                        free = if (!is.na(mem_free)) as.character(mem_free) else ""),
       loadavg = load)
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
  gpus <- list()
  for (l in lines) {
    f <- strsplit(l, ",", fixed = TRUE)[[1]]
    if (length(f) >= 5) {
      gpus[[length(gpus) + 1]] <- list(
        name = trimws(f[1]),
        temperature_c = trimws(f[2]),
        utilization_pct = trimws(f[3]),
        memory_total = trimws(f[4]),
        memory_used = trimws(f[5])
      )
    }
  }
  list(present = length(gpus) > 0, gpus = gpus)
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
    login <- if (!is.null(cl$login_node)) cl$login_node else name
    user <- if (!is.null(cl$ssh_user)) cl$ssh_user else "root"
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
      collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S"),
      state = "collected"
    )

    rec$sinfo <- exec_remote(session, "sinfo -N -l -r")
    rec$scontrol <- exec_remote(session, "scontrol show nodes")
    rec$squeue <- exec_remote(session, "squeue -l -t all")
    rec$partitions <- exec_remote(session, "scontrol show partition")

    write(jsonlite::toJSON(rec, auto_unbox = TRUE, pretty = TRUE),
          file.path(out_dir, "slurm.json"))
    disconnect_remote(session)
  }

  ksl_write_source_state("slurm", "done", current = total, total = total,
                         message = "complete")
  invisible(NULL)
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
  # Slurm data is per-cluster; for now the node record stores the cluster-level
  # slurm.json reference.  A future parser can fold per-node scontrol data.
  NULL
}

#' Merge per-source node data into one node record and write to /etc/ksl-hpc-ops/collection/nodes.
ksl_merge_collection <- function() {
  ksl_ensure_collection_dirs()
  ksl_write_source_state("merge", "running", message = "merging sources")

  racks <- ksl_read_inventory()
  if (is.null(racks)) return(invisible(NULL))

  all_nodes <- list()
  for (i in seq_len(nrow(racks))) {
    hostname <- trimws(as.character(racks$hostname[i]))
    if (!nzchar(hostname)) next

    ipmi <- ksl_read_ipmi(hostname)
    ssh <- ksl_read_ssh(hostname)
    slurm <- ksl_read_slurm(hostname)

    # Start from rack inventory fields.
    merged <- list(
      hostname = hostname,
      rack = if ("rack" %in% names(racks)) trimws(racks$rack[i]) else "",
      ru = if ("ru" %in% names(racks)) trimws(racks$ru[i]) else "",
      type = if ("type" %in% names(racks)) toupper(racks$type[i]) else "",
      cluster = if ("cluster" %in% names(racks)) trimws(racks$cluster[i]) else "",
      high_bw = if ("high_bw" %in% names(racks)) trimws(racks$high_bw[i]) else "",
      low_bw = if ("low_bw" %in% names(racks)) trimws(racks$low_bw[i]) else "",
      bmc_ip = if ("bmc_ip" %in% names(racks)) trimws(racks$bmc_ip[i]) else "",
      bmc_user = if ("bmc_user" %in% names(racks)) trimws(racks$bmc_user[i]) else "",
      power = "unknown",
      sources = list()
    )

    # IPMI layer (authoritative for power state).
    if (!is.null(ipmi) && !is.null(ipmi$state)) {
      merged$sources$ipmi <- list(
        state = ipmi$state,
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
      if (!is.null(ipmi$sensors)) merged$sensors <- ipmi$sensors
      if (!is.null(ipmi$fru)) merged$fru <- ipmi$fru
      if (!is.null(ipmi$sel)) merged$sel <- ipmi$sel
      if (!is.null(ipmi$mc_info)) merged$mc_info <- ipmi$mc_info
    }

    # SSH layer.
    if (!is.null(ssh) && !is.null(ssh$state)) {
      merged$sources$ssh <- list(
        state = ssh$state,
        status = ssh$ssh_status,
        os = if (!is.null(ssh$os)) ssh$os else list(),
        hardware = if (!is.null(ssh$hardware)) ssh$hardware else list(),
        gpu = if (!is.null(ssh$gpu)) ssh$gpu else list(),
        collected_at = ssh$collected_at
      )
      merged$ssh_status <- ssh$ssh_status
      if (!is.null(ssh$os) && length(ssh$os) > 0) merged$os <- ssh$os
      if (!is.null(ssh$hardware) && length(ssh$hardware) > 0) merged$hardware <- ssh$hardware
      if (!is.null(ssh$gpu) && isTRUE(ssh$gpu$present)) merged$gpu <- ssh$gpu
    }

    # Slurm layer (placeholder; real parser will fold cluster data by hostname).
    if (!is.null(slurm) && !is.null(slurm$state)) {
      merged$sources$slurm <- list(state = slurm$state, data = slurm)
    }

    all_nodes[[hostname]] <- merged
    node_file <- file.path(KSL_NODES_DIR, paste0(hostname, ".json"))
    write(jsonlite::toJSON(merged, auto_unbox = TRUE, pretty = TRUE), node_file)
  }

  # Write the full merged snapshot.
  write(jsonlite::toJSON(list(
    nodes = all_nodes,
    generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S")
  ), auto_unbox = TRUE, pretty = TRUE), file.path(KSL_MERGED_DIR, "all.json"))

  ksl_write_source_state("merge", "done", nodes = length(all_nodes), message = "complete")
  invisible(NULL)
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
  if (is.null(sources)) sources <- c("ipmi", "ssh", "slurm")

  racks <- ksl_read_inventory()
  clusters <- ksl_load_clusters()

  # IPMI is the authority for power state; run first.
  if ("ipmi" %in% sources) {
    if (force || ksl_source_stale("ipmi")) {
      ksl_collect_ipmi(racks)
    } else {
      ksl_write_source_state("ipmi", "done", current = 1, total = 1,
                             message = "reusing fresh IPMI data")
    }
  }

  # SSH only for powered-on nodes.
  if ("ssh" %in% sources) {
    if (force || ksl_source_stale("ssh")) {
      ksl_collect_ssh(racks)
    } else {
      ksl_write_source_state("ssh", "done", current = 1, total = 1,
                             message = "reusing fresh SSH data")
    }
  }

  # Slurm, independent.
  if ("slurm" %in% sources) {
    if (force || ksl_source_stale("slurm")) {
      ksl_collect_slurm(clusters)
    } else {
      ksl_write_source_state("slurm", "done", current = 1, total = 1,
                             message = "reusing fresh Slurm data")
    }
  }

  ksl_merge_collection()
}
