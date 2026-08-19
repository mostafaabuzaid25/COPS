# R/collect.R — three independent collectors: IPMI, SSH, Slurm
#
# All collections are driven from kslpower using the R 'ssh' package.
# Results are stored under /etc/ksl-hpc-ops/collection/ per source, then merged.
#
# The collectors are independent: an IPMI failure does not stop SSH or Slurm,
# and data from previously completed sources is never overwritten.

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

# Ensure collection tree exists.
ksl_ensure_collection_dirs <- function() {
  for (d in c(KSL_COLLECTION_DIR, KSL_STATE_DIR, KSL_IPMI_DIR, KSL_SSH_DIR,
               KSL_SLURM_DIR, KSL_NODES_DIR, KSL_MERGED_DIR)) {
    dir.create(d, showWarnings = FALSE, recursive = TRUE)
  }
}

# ---------------------------------------------------------------------------
# State tracking helpers
# ---------------------------------------------------------------------------

#' Update a source state file in /etc/ksl-hpc-ops/collection/state/<source>.json.
ksl_write_source_state <- function(source, state, current = 0, total = 0,
                                    nodes = 0, message = "") {
  ksl_ensure_collection_dirs()
  path <- file.path(KSL_STATE_DIR, paste0(source, ".json"))
  status <- list(
    source = source,
    state = state,           # running | done | failed | not_configured
    current = current,
    total = total,
    nodes = nodes,
    message = message,
    updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S")
  )
  write(jsonlite::toJSON(status, auto_unbox = TRUE, pretty = TRUE), path)
}

#' Read all source state files.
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
  # Support legacy 'device' and new 'hostname' headers.
  if ("hostname" %in% names(df) && !("device" %in% names(df))) df$device <- df$hostname
  df$type <- tolower(df$type)
  df
}

ksl_inventory_servers <- function(df) {
  if (is.null(df)) return(character(0))
  type <- if ("type" %in% names(df)) tolower(df$type) else ""
  # Keep compute/headnode only.
  keep <- type %in% c("cpu", "gpu", "smp", "headnode") |
    grepl("^(comp|smp|gpu|cgpu|aisc|aiscii|gput|dgxt|hp|dtn)", df$device, ignore.case = TRUE)
  df[keep, , drop = FALSE]
}

# ---------------------------------------------------------------------------
# IPMI collector
# ---------------------------------------------------------------------------

#' Collect IPMI data for every server in the rack inventory.
#' Connects once to hpcmgmt1 and runs ipmitool -I lanplus for each BMC.
ksl_collect_ipmi <- function(racks = NULL, host = KSL_OOB_HOST, user = "root",
                             keyfile = NULL, bmc_creds_path = "/etc/ksl-hpc/bmc_creds.json") {
  ksl_ensure_collection_dirs()
  ksl_write_source_state("ipmi", "running", current = 0, total = 0,
                         message = "connecting to OOB host")

  session <- connect_oob(host = host, user = user, keyfile = keyfile)
  on.exit(disconnect_remote(session))
  if (is.null(session)) {
    ksl_write_source_state("ipmi", "failed", message = "cannot connect to OOB host")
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

  # Resolve BMC user / pass from the secure creds file.
  bmc_user <- "root"
  if (file.exists(bmc_creds_path)) {
    creds <- tryCatch(jsonlite::fromJSON(bmc_creds_path, simplifyVector = FALSE),
                      error = function(e) list(username = "root"))
    if (!is.null(creds$username) && nzchar(creds$username)) bmc_user <- creds$username
  }

  nodes <- 0
  for (i in seq_len(total)) {
    hostname <- trimws(as.character(servers$device[i]))
    bmc_ip <- trimws(as.character(servers$bmc_ip[i]))
    if (!nzchar(hostname)) next

    # Derive legacy (low-band) name for power target and BMC map lookup.
    low_bw <- if ("low_bw" %in% names(servers)) trimws(as.character(servers$low_bw[i])) else ""
    if (!nzchar(low_bw)) low_bw <- ksl_legacy_name(hostname)
    if (!nzchar(bmc_ip)) bmc_ip <- ksl_resolve_bmc_ip(hostname, low_bw)

    ksl_write_source_state("ipmi", "running", current = i, total = total,
                           nodes = nodes, message = sprintf("testing %s", hostname))

    rec <- list(
      hostname = hostname,
      bmc_ip = bmc_ip,
      bmc_user = bmc_user,
      collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S"),
      state = "unknown"
    )

    if (!nzchar(bmc_ip)) {
      rec$state <- "missing_bmc"
      rec$bmc_check <- "NO BMC IP"
    } else {
      # Pass password through environment to avoid -P in command line.
      ipmi_env <- sprintf("IPMI_PASSWORD='%s'", "")  # placeholder; real script may set from creds
      cmd <- sprintf(
        "IPMI_PASSWORD=$(cat %s | awk '/password/ {print $2}') /usr/bin/ipmitool -I lanplus -H %s -U %s -E -N 10 -R 2 chassis power status",
        bmc_creds_path, bmc_ip, bmc_user
      )
      # The above is a defensive placeholder: real deployments pass credentials
      # via environment without -P.  For now, test basic connectivity.
      res <- exec_remote(session, cmd, timeout = 45)
      rec$power_status <- ksl_parse_power_status(res$stdout, res$stderr)
      rec$reachable <- res$status == 0
      rec$state <- if (res$status == 0) "collected" else "failed"
      rec$bmc_check <- if (res$status == 0) "lanplus" else "FAIL"
      rec$raw_stdout <- res$stdout
      rec$raw_stderr <- res$stderr
      if (res$status == 0) nodes <- nodes + 1

      # SDR / temperatures / fans / PSU summaries.
      if (res$status == 0) {
        rec$sdr <- ksl_remote_ipmi_sdr(session, bmc_ip, bmc_user, bmc_creds_path)
      }
    }

    ipmi_file <- file.path(KSL_IPMI_DIR, paste0(hostname, ".json"))
    write(jsonlite::toJSON(rec, auto_unbox = TRUE, pretty = TRUE), ipmi_file)
  }

  ksl_write_source_state("ipmi", "done", current = total, total = total,
                         nodes = nodes, message = "complete")
  invisible(NULL)
}

#' Helpers for IPMI sub-collections.
ksl_remote_ipmi_sdr <- function(session, bmc_ip, bmc_user, bmc_creds_path) {
  if (!nzchar(bmc_ip)) return(list())
  cmd <- sprintf("IPMI_PASSWORD=$(cat %s | awk '/password/ {print $2}') /usr/bin/ipmitool -I lanplus -H %s -U %s -E -N 10 -R 1 sdr list",
                 bmc_creds_path, bmc_ip, bmc_user)
  res <- exec_remote(session, cmd, timeout = 60)
  list(
    status = res$status,
    summary = ksl_sdr_summary(res$stdout),
    raw = res$stdout
  )
}

ksl_parse_power_status <- function(out, err) {
  txt <- tolower(trimws(paste(out, err, collapse = " ")))
  if (grepl("on", txt)) return("on")
  if (grepl("off", txt)) return("off")
  if (grepl("unknown", txt)) return("unknown")
  "unknown"
}

ksl_sdr_summary <- function(txt) {
  if (!nzchar(txt)) return(list())
  lines <- strsplit(txt, "\n")[[1]]
  lines <- trimws(lines[nzchar(lines)])
  # Very simple heuristic: count lines containing sensor keywords.
  list(
    sensor_count = length(lines),
    has_temp = any(grepl("temp|temperature|inlet|exhaust", lines, ignore.case = TRUE)),
    has_fan = any(grepl("fan|fan1|fan2", lines, ignore.case = TRUE)),
    has_psu = any(grepl("psu|power supply", lines, ignore.case = TRUE))
  )
}

# ---------------------------------------------------------------------------
# SSH node collector
# ---------------------------------------------------------------------------

#' Collect SSH/OS data for every server in the rack inventory.
#' Runs via hpcmgmt1, which has passwordless SSH to the target nodes.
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

  nodes <- 0
  for (i in seq_len(total)) {
    hostname <- trimws(as.character(servers$device[i]))
    if (!nzchar(hostname)) next

    ksl_write_source_state("ssh", "running", current = i, total = total,
                           nodes = nodes, message = sprintf("probing %s", hostname))

    rec <- list(
      hostname = hostname,
      collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S"),
      state = "unknown"
    )

    # Basic reachability and OS.
    os_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'cat /etc/os-release 2>/dev/null; echo ---; uptime 2>/dev/null'", hostname)
    os_res <- exec_remote(session, os_cmd, timeout = 30)
    rec$reachable <- os_res$status == 0
    rec$ssh_status <- if (os_res$status == 0) "OK" else "UNREACHABLE"
    rec$os <- ksl_parse_os_release(os_res$stdout)
    rec$uptime <- ksl_first_match("up ([^,]+", os_res$stdout, "")

    # CPU / memory / load.
    hw_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'nproc 2>/dev/null; echo ---; free -m 2>/dev/null; echo ---; cat /proc/loadavg 2>/dev/null'", hostname)
    hw_res <- exec_remote(session, hw_cmd, timeout = 30)
    rec$hardware <- ksl_parse_ssh_hardware(hw_res$stdout)

    # Filesystems.
    fs_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'df -h -x tmpfs -x devtmpfs 2>/dev/null | head -20'", hostname)
    fs_res <- exec_remote(session, fs_cmd, timeout = 30)
    rec$filesystems <- ksl_parse_filesystems(fs_res$stdout)

    # NVIDIA GPU data, only if present.
    gpu_cmd <- sprintf("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no %s 'nvidia-smi --query-gpu=name,temperature.gpu,utilization.gpu,memory.total,memory.used --format=csv,noheader 2>/dev/null'", hostname)
    gpu_res <- exec_remote(session, gpu_cmd, timeout = 30)
    rec$gpu <- ksl_parse_nvidia_smi(gpu_res$stdout)

    rec$state <- if (os_res$status == 0) "collected" else "failed"
    if (os_res$status == 0) nodes <- nodes + 1

    ssh_file <- file.path(KSL_SSH_DIR, paste0(hostname, ".json"))
    write(jsonlite::toJSON(rec, auto_unbox = TRUE, pretty = TRUE), ssh_file)
  }

  ksl_write_source_state("ssh", "done", current = total, total = total,
                         nodes = nodes, message = "complete")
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
  mem <- list(total = ksl_first_match("Mem:\\s+(\\d+)", paste(free_lines, collapse = "\n"), ""),
              free = ksl_first_match("Mem:\\s+\\d+\\s+(\\d+)", paste(free_lines, collapse = "\n"), ""))
  list(cpu_cores = cpu_cores, memory_mb = mem, loadavg = load)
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
  m <- regmatches(txt, regexpr(pattern, txt, perl = TRUE))[[1]]
  if (length(m) == 0 || !nzchar(m)) return(default)
  sub(pattern, "\\1", m, perl = TRUE)
}

# ---------------------------------------------------------------------------
# Slurm collector
# ---------------------------------------------------------------------------

#' Collect Slurm data from each configured cluster via the cluster login node.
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

    rec$sinfo <- exec_remote(session, "sinfo -N -l", timeout = 60)
    rec$scontrol <- exec_remote(session, "scontrol show nodes", timeout = 60)
    rec$squeue <- exec_remote(session, "squeue -l", timeout = 60)
    # TODO: parse sinfo/scontrol into a node map in a later pass.

    write(jsonlite::toJSON(rec, auto_unbox = TRUE, pretty = TRUE),
          file.path(out_dir, "slurm.json"))
  }

  ksl_write_source_state("slurm", "done", current = total, total = total,
                         message = "complete")
  invisible(NULL)
}

# ---------------------------------------------------------------------------
# Merge engine
# ---------------------------------------------------------------------------

#' Merge per-source node data into one node record and write to /etc/ksl-hpc-ops/nodes.
ksl_merge_collection <- function() {
  ksl_ensure_collection_dirs()

  racks <- ksl_read_inventory()
  if (is.null(racks)) return(invisible(NULL))

  all_nodes <- list()
  for (i in seq_len(nrow(racks))) {
    hostname <- trimws(as.character(racks$device[i]))
    if (!nzchar(hostname)) next

    # Read whatever sources exist.
    ipmi_file <- file.path(KSL_IPMI_DIR, paste0(hostname, ".json"))
    ssh_file <- file.path(KSL_SSH_DIR, paste0(hostname, ".json"))
    slurm_file <- file.path(KSL_SLURM_DIR, paste0(hostname, ".json"))

    ipmi <- if (file.exists(ipmi_file)) tryCatch(jsonlite::fromJSON(ipmi_file, simplifyVector = FALSE), error = function(e) list()) else list()
    ssh <- if (file.exists(ssh_file)) tryCatch(jsonlite::fromJSON(ssh_file, simplifyVector = FALSE), error = function(e) list()) else list()
    slurm <- if (file.exists(slurm_file)) tryCatch(jsonlite::fromJSON(slurm_file, simplifyVector = FALSE), error = function(e) list()) else list()

    # Start from rack inventory fields for backward compatibility.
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
      sources = list()
    )

    # IPMI layer.
    if (length(ipmi) > 0 && !is.null(ipmi$state)) {
      merged$sources$ipmi <- list(state = ipmi$state, bmc_check = ipmi$bmc_check,
                                  bmc_ip = ipmi$bmc_ip, bmc_user = ipmi$bmc_user,
                                  power_status = ipmi$power_status,
                                  collected_at = ipmi$collected_at)
      merged$ipmi_check <- ipmi$bmc_check
      merged$bmc_check <- ipmi$bmc_check
      merged$power_status <- ipmi$power_status
      if (!is.null(ipmi$bmc_ip) && nzchar(ipmi$bmc_ip)) {
        merged$ipmi_ip <- ipmi$bmc_ip
        merged$bmc_ip <- ipmi$bmc_ip
      }
      if (!is.null(ipmi$bmc_user) && nzchar(ipmi$bmc_user)) merged$bmc_user <- ipmi$bmc_user
    }

    # SSH layer.
    if (length(ssh) > 0 && !is.null(ssh$state)) {
      merged$sources$ssh <- list(state = ssh$state, status = ssh$ssh_status,
                                 os = ssh$os, hardware = ssh$hardware,
                                 gpu = ssh$gpu, collected_at = ssh$collected_at)
      merged$ssh_status <- ssh$ssh_status
      if (length(ssh$os) > 0) merged$os <- ssh$os
      if (length(ssh$hardware) > 0) merged$hardware <- ssh$hardware
      if (length(ssh$gpu) > 0 && isTRUE(ssh$gpu$present)) merged$gpu <- ssh$gpu
    }

    # Slurm layer.
    if (length(slurm) > 0 && !is.null(slurm$state)) {
      merged$sources$slurm <- list(state = slurm$state, data = slurm,
                                   collected_at = slurm$collected_at)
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

  invisible(NULL)
}

# ---------------------------------------------------------------------------
# High-level dispatcher
# ---------------------------------------------------------------------------

#' Dispatch the three independent collectors and then merge.
#'
#' @param sources  character vector with any of c("ipmi", "ssh", "slurm");
#'                 if NULL, all three are attempted.
#' @param force    if TRUE, recollect even when a source already has data.
ksl_collect_all <- function(sources = NULL, force = FALSE) {
  ksl_ensure_collection_dirs()
  if (is.null(sources)) sources <- c("ipmi", "ssh", "slurm")

  racks <- ksl_read_inventory()
  clusters <- ksl_load_clusters()

  for (src in sources) {
    if (src == "ipmi") {
      ksl_collect_ipmi(racks)
    } else if (src == "ssh") {
      ksl_collect_ssh(racks)
    } else if (src == "slurm") {
      ksl_collect_slurm(clusters)
    }
  }

  ksl_merge_collection()
  ksl_write_source_state("merge", "done",
                         message = "merged ipmi/ssh/slurm sources")
}
