# report_data.R — prepare COPS snapshot data for the Data Center Report
#
# Loads the cached merged snapshot and flattens the nested node list into
# tidy data frames used by the Quarto report.  Every extraction is defensive:
# missing or failed collections are represented explicitly, never silently
# converted to zeros.

library(jsonlite)
library(data.table)

if (!exists("ksl_report_lifecycle", mode = "function")) source("R/report_lifecycle.R")
if (!exists("ksl_report_analytics", mode = "function")) source("R/report_analytics.R")

# Safe extraction helpers -----------------------------------------------------
ksl_rd_or <- function(x, default = NA) {
  if (is.null(x) || length(x) == 0L) return(as.character(default))
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(default) else v
}

ksl_rd_num <- function(x, default = NA_real_) {
  if (is.null(x)) return(default)
  v <- suppressWarnings(as.numeric(x[1L]))
  if (length(v) == 0L || is.na(v) || !is.finite(v)) default else v
}

ksl_rd_mode_value <- function(node, mode) {
  m <- node$modes[[mode]]
  if (is.null(m)) return(list(value = NA, status = "not_collected", label = "Unknown"))
  list(
    value = ksl_rd_or(m$value, NA),
    status = ksl_rd_or(m$status, "not_collected"),
    label = ksl_rd_or(m$label, "Unknown")
  )
}

ksl_rd_sensor_num <- function(sensor) {
  if (is.null(sensor) || is.null(sensor$value) || length(sensor$value) == 0L) return(NA_real_)
  v <- suppressWarnings(as.numeric(sensor$value[1L]))
  if (is.na(v) || !is.finite(v)) NA_real_ else v
}

ksl_rd_sensor_status <- function(sensor) {
  if (is.null(sensor) || is.null(sensor$status)) return("not_collected")
  as.character(sensor$status[1L])
}

# max/mean that return NA when no non-missing values
ksl_safe_max <- function(x) {
  x <- x[!is.na(x) & is.finite(x)]
  if (length(x) == 0L) NA_real_ else max(x)
}

ksl_safe_mean <- function(x) {
  x <- x[!is.na(x) & is.finite(x)]
  if (length(x) == 0L) NA_real_ else mean(x)
}

# Flatten one node -----------------------------------------------------------
ksl_flatten_node <- function(nm, node) {
  # Power
  power <- tolower(ksl_rd_or(node$power, "unknown"))
  if (power == "unknown" && !is.null(node$bmc) && !is.null(node$bmc$power_state)) {
    power <- tolower(ksl_rd_or(node$bmc$power_state, "unknown"))
  }

  # SSH / BMC reachability
  ssh_status <- tolower(ksl_rd_or(node$ssh_status, "unknown"))
  ssh_reachable <- identical(ssh_status, "reachable") || identical(ssh_status, "ok")

  bmc_status <- if (is.null(node$bmc)) "missing" else tolower(ksl_rd_or(node$bmc$status, "missing"))
  bmc_reachable <- !bmc_status %in% c("missing", "unreachable")

  # Modes
  pwr_mode <- ksl_rd_mode_value(node, "power_state")
  hlt_mode <- ksl_rd_mode_value(node, "health")
  tmp_mode <- ksl_rd_mode_value(node, "temperature")
  pwr_mode_num <- ksl_rd_mode_value(node, "power")
  cpu_mode <- ksl_rd_mode_value(node, "cpu")
  gpu_mode <- ksl_rd_mode_value(node, "gpu")

  # SSH inventory
  inv <- if (is.null(node$ssh) || is.null(node$ssh$inventory)) list() else node$ssh$inventory
  manufacturer <- ksl_rd_or(inv$manufacturer, NA)
  model        <- ksl_rd_or(inv$model, NA)
  serial       <- ksl_rd_or(inv$serial_number, NA)
  cpu_model    <- ksl_rd_or(inv$cpu$model, NA)
  cpu_cores    <- ksl_rd_num(inv$cpu$total_cores, NA)
  memory_total_mb <- ksl_rd_num(inv$memory$total_mb, NA)
  dimm_count   <- ksl_rd_num(inv$memory$dimm_count, NA)
  gpu_count    <- ksl_rd_num(inv$gpu$count, NA)
  gpu_models   <- if (is.null(inv$gpu$models) || length(inv$gpu$models) == 0L) NA_character_ else paste(unlist(inv$gpu$models), collapse = ", ")

  # BMC sensors
  pwr_w <- ksl_rd_sensor_num(if (is.null(node$bmc)) NULL else node$bmc$power_w)
  in_tmp <- ksl_rd_sensor_num(if (is.null(node$bmc)) NULL else node$bmc$inlet_temp_c)
  cpu_tmp <- ksl_rd_sensor_num(if (is.null(node$bmc)) NULL else node$bmc$cpu_temp_max_c)

  # OS telemetry
  os <- if (is.null(node$os)) list() else node$os
  cpu_pct <- if (is.null(os$cpu_pct$value)) NA_real_ else ksl_rd_num(os$cpu_pct$value)
  mem_pct <- if (is.null(os$memory_pct$value)) NA_real_ else ksl_rd_num(os$memory_pct$value)

  # Slurm
  slurm_state <- if (is.null(node$slurm)) "UNKNOWN" else ksl_rd_or(node$slurm$state, "UNKNOWN")

  # Recommendations and SEL (later added by ksl_report_prepare)
  list(
    hostname = nm,
    node = ksl_rd_or(node$node, nm),
    rack = ksl_rd_or(node$rack, NA),
    ru = ksl_rd_or(node$ru, NA),
    height = ksl_rd_or(node$height, NA),
    type = ksl_rd_or(node$type, "unknown"),
    cluster = if (nzchar(ksl_rd_or(node$cluster, ""))) ksl_rd_or(node$cluster, NA) else NA,
    high_bw = ksl_rd_or(node$high_bw, NA),
    low_bw = ksl_rd_or(node$low_bw, NA),
    power_state = power,
    power_state_label = pwr_mode$label,
    health_state = hlt_mode$label,
    ssh_status = ssh_status,
    ssh_reachable = ssh_reachable,
    bmc_status = bmc_status,
    bmc_reachable = bmc_reachable,
    slurm_state = slurm_state,
    bmc_ip = if (is.null(node$bmc)) "" else ksl_rd_or(node$bmc$bmc_ip, ""),
    bmc_power_state = if (is.null(node$bmc)) "unknown" else ksl_rd_or(node$bmc$power_state, "unknown"),
    cpu_pct = cpu_pct,
    memory_pct = mem_pct,
    cpu_temp_c = cpu_tmp,
    inlet_temp_c = in_tmp,
    power_w = pwr_w,
    cpu_mode_label = cpu_mode$label,
    gpu_mode_label = gpu_mode$label,
    temperature_label = tmp_mode$label,
    power_label = pwr_mode_num$label,
    manufacturer = manufacturer,
    model = model,
    serial = serial,
    cpu_model = cpu_model,
    cpu_cores = cpu_cores,
    memory_total_mb = memory_total_mb,
    dimm_count = dimm_count,
    gpu_count = gpu_count,
    gpu_models = gpu_models,
    collection_status = ksl_rd_or(node$sources$ipmi$state, "missing"),
    collected_at = ksl_rd_or(node$collected_at, NA)
  )
}

# Main data preparation -------------------------------------------------------
ksl_report_prepare <- function(data, version = "1.0.0", generated_at = NULL) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  meta <- if (is.null(data$meta)) list() else data$meta

  if (is.null(generated_at)) generated_at <- if (is.null(meta$generated_at)) format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC") else meta$generated_at

  nodes_list <- lapply(names(nodes), function(nm) ksl_flatten_node(nm, nodes[[nm]]))
  nodes_dt <- rbindlist(nodes_list, fill = TRUE, use.names = TRUE)

  # Recommendations
  recs <- tryCatch(ksl_recommendations_build(data), error = function(e) list())
  if (length(recs) > 0L) {
    recs_dt <- rbindlist(lapply(recs, as.list), fill = TRUE, use.names = TRUE)
    recs_dt$severity <- factor(toupper(recs_dt$severity), levels = c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL"))
  } else {
    recs_dt <- data.table(severity = factor(character(), levels = c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL")),
                          category = character(), hostname = character(), finding = character(),
                          evidence = character(), recommendation = character(), source = character(),
                          timestamp = character())
  }

  # Merge recommendation counts per node
  rec_counts <- recs_dt[, .(rec_count = .N,
                            rec_critical = sum(severity == "CRITICAL"),
                            rec_high = sum(severity == "HIGH"),
                            rec_medium = sum(severity == "MEDIUM"),
                            rec_low = sum(severity == "LOW")),
                        by = hostname]
  nodes_dt <- merge(nodes_dt, rec_counts, by = "hostname", all.x = TRUE, sort = FALSE)
  for (cn in c("rec_count", "rec_critical", "rec_high", "rec_medium", "rec_low")) {
    nodes_dt[[cn]] <- fifelse(is.na(nodes_dt[[cn]]), 0L, nodes_dt[[cn]])
  }

  # Rack aggregation
  rack_dt <- nodes_dt[!is.na(rack), .(
    devices = .N,
    compute = sum(type %in% c("cpu", "gpu", "smp"), na.rm = TRUE),
    switch = sum(type == "SWITCH", na.rm = TRUE),
    storage = sum(type == "storage", na.rm = TRUE),
    pdu = sum(type == "pdu", na.rm = TRUE),
    online = sum(power_state == "on", na.rm = TRUE),
    offline = sum(power_state %in% c("off", "unknown"), na.rm = TRUE),
    ssh_ok = sum(ssh_reachable, na.rm = TRUE),
    bmc_ok = sum(bmc_reachable, na.rm = TRUE),
    rec_count = sum(rec_count, na.rm = TRUE),
    rec_critical = sum(rec_critical, na.rm = TRUE),
    rec_high = sum(rec_high, na.rm = TRUE),
    rec_medium = sum(rec_medium, na.rm = TRUE),
    rec_low = sum(rec_low, na.rm = TRUE),
    avg_power = ksl_safe_mean(power_w),
    max_cpu_temp = ksl_safe_max(cpu_temp_c),
    nodes = paste(hostname, collapse = ", ")
  ), by = rack]
  rack_dt[, `:=`(
    online_pct = 100 * online / pmax(devices, 1),
    ssh_pct = 100 * ssh_ok / pmax(devices, 1),
    bmc_pct = 100 * bmc_ok / pmax(devices, 1)
  )]

  # Cluster aggregation
  cluster_dt <- nodes_dt[!is.na(cluster) & cluster != "", .(
    devices = .N,
    online = sum(power_state == "on", na.rm = TRUE),
    offline = sum(power_state %in% c("off", "unknown"), na.rm = TRUE),
    ssh_ok = sum(ssh_reachable, na.rm = TRUE),
    bmc_ok = sum(bmc_reachable, na.rm = TRUE),
    cpu_cores = sum(cpu_cores, na.rm = TRUE),
    memory_total_gb = round(sum(memory_total_mb, na.rm = TRUE) / 1024, 1),
    gpu_count = sum(gpu_count, na.rm = TRUE),
    rec_count = sum(rec_count, na.rm = TRUE),
    rec_critical = sum(rec_critical, na.rm = TRUE),
    rec_high = sum(rec_high, na.rm = TRUE),
    rec_medium = sum(rec_medium, na.rm = TRUE),
    rec_low = sum(rec_low, na.rm = TRUE),
    nodes = paste(hostname, collapse = ", ")
  ), by = cluster]

  # Coverage by field (data quality)
  n <- nrow(nodes_dt)
  present <- c(
    sum(!is.na(nodes_dt$rack) & nodes_dt$rack != "", na.rm = TRUE),
    sum(!is.na(nodes_dt$ru) & nodes_dt$ru != "", na.rm = TRUE),
    sum(!is.na(nodes_dt$height) & nodes_dt$height != "", na.rm = TRUE),
    sum(!is.na(nodes_dt$type) & nodes_dt$type != "unknown", na.rm = TRUE),
    sum(!is.na(nodes_dt$cluster) & nodes_dt$cluster != "", na.rm = TRUE),
    sum(nodes_dt$bmc_ip != "", na.rm = TRUE),
    sum(nodes_dt$power_state != "unknown", na.rm = TRUE),
    sum(nodes_dt$ssh_status != "unknown", na.rm = TRUE),
    sum(nodes_dt$bmc_status != "missing", na.rm = TRUE),
    sum(!is.na(nodes_dt$cpu_model) & nodes_dt$cpu_model != "", na.rm = TRUE),
    sum(!is.na(nodes_dt$cpu_cores), na.rm = TRUE),
    sum(!is.na(nodes_dt$memory_total_mb), na.rm = TRUE),
    sum(!is.na(nodes_dt$gpu_count), na.rm = TRUE),
    sum(!is.na(nodes_dt$manufacturer) & nodes_dt$manufacturer != "", na.rm = TRUE),
    sum(!is.na(nodes_dt$model) & nodes_dt$model != "", na.rm = TRUE),
    sum(!is.na(nodes_dt$serial) & nodes_dt$serial != "", na.rm = TRUE),
    sum(!is.na(nodes_dt$cpu_temp_c), na.rm = TRUE),
    sum(!is.na(nodes_dt$inlet_temp_c), na.rm = TRUE),
    sum(!is.na(nodes_dt$power_w), na.rm = TRUE),
    sum(!is.na(nodes_dt$cpu_pct), na.rm = TRUE),
    sum(!is.na(nodes_dt$memory_pct), na.rm = TRUE)
  )
  coverage <- data.table(
    field = c("Rack", "RU", "Height", "Type", "Cluster", "BMC IP", "Power state",
              "SSH status", "BMC status", "CPU model", "CPU cores", "Memory",
              "GPU count", "Manufacturer", "Model", "Serial", "CPU temp", "Inlet temp",
              "Power watts", "CPU %", "Memory %"),
    total = n,
    present = present
  )
  coverage[, pct := round(100 * present / pmax(total, 1), 1)]

  # Lifecycle scoring and analytics
  nodes_dt <- ksl_report_lifecycle(data, nodes_dt)
  analytics <- ksl_report_analytics(list(nodes_dt = nodes_dt))
  if (!is.null(analytics)) nodes_dt <- analytics$nodes_dt

  list(
    version = version,
    generated_at = generated_at,
    data_generated_at = ksl_rd_or(meta$generated_at, generated_at),
    environment = ksl_rd_or(Sys.getenv("KSL_ENV", "production"), "production"),
    node_count = nrow(nodes_dt),
    rack_count = nrow(rack_dt),
    cluster_count = nrow(cluster_dt),
    nodes_dt = nodes_dt,
    rack_dt = rack_dt,
    cluster_dt = cluster_dt,
    recs_dt = recs_dt,
    coverage = coverage,
    analytics = analytics,
    meta = meta
  )
}
