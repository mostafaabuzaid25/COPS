# report_data.R — flatten and quality-profile a COPS merged snapshot

library(jsonlite)
library(data.table)

if (!exists("cops_safe_or", mode = "function")) {
  .utils_path <- file.path(Sys.getenv("COPS_APP_DIR", "/opt/COPS"), "R", "utils.R")
  if (!file.exists(.utils_path)) .utils_path <- "R/utils.R"
  source(.utils_path)
}

cops_rd_num <- function(x, default = NA_real_) {
  if (is.null(x) || length(x) == 0L) return(default)
  value <- suppressWarnings(as.numeric(unlist(x, recursive = TRUE, use.names = FALSE)[1L]))
  if (length(value) == 0L || !is.finite(value)) default else value
}

cops_rd_text <- function(x, default = NA_character_) {
  if (is.null(x) || length(x) == 0L) return(default)
  value <- trimws(as.character(unlist(x, recursive = TRUE, use.names = FALSE)[1L]))
  if (!length(value) || is.na(value) || !nzchar(value) || tolower(value) %in% c("na", "n/a", "null")) default else value
}

cops_rd_first_num <- function(...) {
  for (candidate in list(...)) {
    value <- cops_rd_num(candidate)
    if (is.finite(value)) return(value)
  }
  NA_real_
}

cops_rd_first_text <- function(...) {
  for (candidate in list(...)) {
    value <- cops_rd_text(candidate)
    if (!is.na(value) && nzchar(value)) return(value)
  }
  NA_character_
}

cops_rd_mode <- function(node, name, field = "label") {
  mode <- node$modes[[name]]
  if (is.null(mode)) return(NA_character_)
  cops_rd_text(mode[[field]])
}

cops_rd_sum <- function(x) {
  x <- suppressWarnings(as.numeric(x))
  x <- x[is.finite(x)]
  if (!length(x)) NA_real_ else sum(x)
}

cops_rd_mean <- function(x) {
  x <- suppressWarnings(as.numeric(x))
  x <- x[is.finite(x)]
  if (!length(x)) NA_real_ else mean(x)
}


cops_rd_processor_summary <- function(inventory, hardware) {
  processors <- inventory$processors
  if (is.null(processors)) processors <- list()
  models <- unique(Filter(nzchar, vapply(processors, function(x) {
    value <- cops_rd_first_text(x$model, x$version)
    ifelse(is.na(value), "", value)
  }, character(1))))
  cores <- cops_rd_sum(vapply(processors, function(x) cops_rd_first_num(x$physical_cores), numeric(1)))
  threads <- cops_rd_sum(vapply(processors, function(x) cops_rd_first_num(x$threads), numeric(1)))
  list(
    model = if (length(models)) paste(models, collapse = "; ") else NA_character_,
    sockets = if (length(processors)) length(processors) else NA_real_,
    cores = cops_rd_first_num(hardware$cpu_cores, cores),
    threads = cops_rd_first_num(threads, hardware$cpu_cores)
  )
}

cops_rd_memory_mb <- function(inventory, hardware, os) {
  modules <- inventory$memory
  module_total <- NA_real_
  if (is.list(modules) && length(modules)) {
    module_total <- cops_rd_sum(vapply(modules, function(x) cops_rd_first_num(x$size), numeric(1)))
  }
  cops_rd_first_num(hardware$memory_mb$total, os$memory_total_mb$value, module_total)
}

cops_rd_gpu_summary <- function(node) {
  gpu <- node$gpu
  devices <- gpu$devices
  if (is.null(devices)) devices <- list()
  models <- unique(Filter(nzchar, c(
    ifelse(is.na(cops_rd_text(gpu$model)), "", cops_rd_text(gpu$model)),
    vapply(devices, function(x) {
      value <- cops_rd_first_text(x$name, x$brand, x$model)
      ifelse(is.na(value), "", value)
    }, character(1))
  )))
  count <- cops_rd_first_num(gpu$count, if (length(devices)) length(devices) else NA_real_)
  util <- cops_rd_first_num(gpu$utilization_pct,
                            cops_rd_mean(vapply(devices, function(x) cops_rd_num(x$utilization_pct), numeric(1))))
  power <- cops_rd_first_num(gpu$power_total_w,
                             cops_rd_sum(vapply(devices, function(x) cops_rd_num(x$power_w), numeric(1))))
  list(
    count = count,
    models = if (length(models)) paste(models, collapse = "; ") else NA_character_,
    utilization_pct = util,
    power_w = power
  )
}

cops_rd_bios_date <- function(x) {
  value <- cops_rd_text(x)
  if (is.na(value)) return(as.Date(NA))
  # tryFormats still stops (not warns) when no format matches — contain
  # the error so one vendor date shape cannot kill the report build.
  parsed <- tryCatch(
    suppressWarnings(as.Date(value, tryFormats = c("%m/%d/%Y", "%Y-%m-%d",
                                                  "%d/%m/%Y"))),
    error = function(e) as.Date(NA))
  if (!length(parsed)) as.Date(NA) else parsed
}

cops_flatten_node <- function(hostname, node) {
  inventory <- node$inventory
  hardware <- node$hardware
  os <- node$os
  slurm <- node$slurm
  bmc <- node$bmc
  ssh <- node[["ssh"]]
  if (is.null(inventory)) inventory <- list()
  if (is.null(hardware)) hardware <- list()
  if (is.null(os)) os <- list()
  if (is.null(slurm)) slurm <- list()
  if (is.null(bmc)) bmc <- list()
  if (!is.list(ssh)) ssh <- list()

  processor <- cops_rd_processor_summary(inventory, hardware)
  gpu <- cops_rd_gpu_summary(node)
  type <- toupper(cops_rd_first_text(node$profile %||% node$type, "UNKNOWN"))
  # Server-class scope is the registry predicate — server/head/storage
  # kinds are agent-managed; infrastructure devices are not.
  is_server_class <- cops_profile_is_managed(
    cops_or_dash(node$profile %||% node$type, ""))
  cluster_raw <- cops_rd_text(node$cluster)
  ssh_status <- tolower(cops_rd_first_text(node[["ssh_status"]], ssh$status, "unknown"))
  bmc_status <- tolower(cops_rd_first_text(bmc$status, "missing"))
  power_state <- tolower(cops_rd_first_text(node$power, bmc$power_state, "unknown"))
  health_state <- toupper(cops_rd_first_text(cops_rd_mode(node, "health"), node$health, bmc$health, "UNKNOWN"))
  slurm_cpu_allocated <- cops_rd_num(slurm$cpu_allocated)
  slurm_cpu_total <- cops_rd_num(slurm$cpu_total)
  slurm_gpu_allocated <- cops_rd_num(slurm$gpu_allocated)
  slurm_gpu_total <- cops_rd_num(slurm$gpu_total)
  cpu_alloc_pct <- if (is.finite(slurm_cpu_allocated) && is.finite(slurm_cpu_total) && slurm_cpu_total > 0) {
    100 * slurm_cpu_allocated / slurm_cpu_total
  } else NA_real_
  gpu_alloc_pct <- if (is.finite(slurm_gpu_allocated) && is.finite(slurm_gpu_total) && slurm_gpu_total > 0) {
    100 * slurm_gpu_allocated / slurm_gpu_total
  } else NA_real_
  allocation_pct <- if (type == "GPU" && is.finite(gpu_alloc_pct)) gpu_alloc_pct else cpu_alloc_pct

  list(
    hostname = hostname,
    node = cops_rd_first_text(node$node, hostname),
    rack = cops_rd_text(node$rack),
    ru = cops_rd_num(node$ru),
    height = cops_rd_num(node$height),
    profile = type,
    asset_scope = if (is_server_class) "Server" else "Infrastructure",
    retirement_eligible = is_server_class,
    cluster = if (is.na(cluster_raw)) "Not assigned" else cluster_raw,
    cluster_assigned = !is.na(cluster_raw),
    ssh_host = cops_rd_text(node$ssh_host),
    power_state = power_state,
    health_state = health_state,
    ssh_status = ssh_status,
    ssh_reachable = ssh_status %in% c("reachable", "ok", "collected"),
    bmc_status = bmc_status,
    bmc_reachable = bmc_status %in% c("ok", "reachable", "collected"),
    bmc_ip = cops_rd_first_text(bmc$bmc_ip, node$bmc_ip, ""),
    slurm_state = toupper(cops_rd_first_text(slurm$state, "UNKNOWN")),
    slurm_cpu_allocated = slurm_cpu_allocated,
    slurm_cpu_total = slurm_cpu_total,
    slurm_cpu_alloc_pct = cpu_alloc_pct,
    slurm_gpu_allocated = slurm_gpu_allocated,
    slurm_gpu_total = slurm_gpu_total,
    slurm_gpu_alloc_pct = gpu_alloc_pct,
    allocation_pct = allocation_pct,
    active_jobs = cops_rd_num(slurm$active_jobs),
    manufacturer = cops_rd_first_text(hardware$manufacturer, inventory$system$manufacturer),
    model = cops_rd_first_text(hardware$model, inventory$system$product_name, bmc$fru$product_name),
    serial = cops_rd_first_text(hardware$serial, inventory$system$serial, bmc$fru$product_serial),
    bios_version = cops_rd_first_text(hardware$bios_version, inventory$system$bios_version),
    bios_date = cops_rd_bios_date(inventory$system$bios_release_date),
    cpu_model = processor$model,
    cpu_sockets = processor$sockets,
    cpu_cores = processor$cores,
    cpu_threads = processor$threads,
    memory_total_mb = cops_rd_memory_mb(inventory, hardware, os),
    gpu_count = gpu$count,
    gpu_models = gpu$models,
    gpu_utilization_pct = gpu$utilization_pct,
    gpu_power_w = gpu$power_w,
    os_name = cops_rd_text(os$name),
    os_version = cops_rd_text(os$version),
    kernel = cops_rd_first_text(hardware$kernel, os$kernel),
    cpu_pct = cops_rd_num(os$cpu_pct$value),
    memory_pct = cops_rd_num(os$memory_pct$value),
    power_w = cops_rd_num(bmc$power_w$value),
    cpu_temp_c = cops_rd_num(bmc$cpu_temp_max_c$value),
    inlet_temp_c = cops_rd_num(bmc$inlet_temp_c$value),
    sel_count = cops_rd_num(bmc$sel$count),
    collection_status = cops_rd_first_text(node$sources$ssh$state, node$sources$ipmi$state, "missing"),
    collected_at = cops_rd_first_text(node$collected_at, bmc$collected_at, slurm$collected_at)
  )
}

cops_rd_coverage <- function(nodes_dt) {
  server <- nodes_dt[retirement_eligible == TRUE]
  make_row <- function(field, values, cohort, denominator) {
    present <- sum(values, na.rm = TRUE)
    data.table(field = field, cohort = cohort, total = denominator, present = present,
               missing = max(denominator - present, 0L),
               pct = if (denominator > 0L) round(100 * present / denominator, 1) else NA_real_)
  }
  all_text <- function(column) !is.na(column) & nzchar(trimws(as.character(column)))
  rows <- list(
    make_row("Rack", all_text(nodes_dt$rack), "All managed assets", nrow(nodes_dt)),
    make_row("Asset profile", all_text(nodes_dt$profile) & nodes_dt$profile != "UNKNOWN", "All managed assets", nrow(nodes_dt)),
    make_row("Cluster assignment", nodes_dt$cluster_assigned, "All managed assets", nrow(nodes_dt)),
    make_row("BMC address", all_text(nodes_dt$bmc_ip), "All managed assets", nrow(nodes_dt)),
    make_row("Manufacturer", all_text(server$manufacturer), "Server assets", nrow(server)),
    make_row("Model", all_text(server$model), "Server assets", nrow(server)),
    make_row("Serial", all_text(server$serial), "Server assets", nrow(server)),
    make_row("BIOS release date", !is.na(server$bios_date), "Server assets", nrow(server)),
    make_row("CPU model", all_text(server$cpu_model), "Server assets", nrow(server)),
    make_row("CPU cores", is.finite(server$cpu_cores) & server$cpu_cores > 0, "Server assets", nrow(server)),
    make_row("Memory capacity", is.finite(server$memory_total_mb) & server$memory_total_mb > 0, "Server assets", nrow(server)),
    make_row("GPU inventory", is.finite(server$gpu_count), "Server assets", nrow(server)),
    make_row("Operating system", all_text(server$os_name) & all_text(server$os_version), "Server assets", nrow(server)),
    make_row("Kernel", all_text(server$kernel), "Server assets", nrow(server)),
    make_row("Current CPU utilization", is.finite(server$cpu_pct), "Server assets", nrow(server)),
    make_row("Current memory utilization", is.finite(server$memory_pct), "Server assets", nrow(server)),
    make_row("Current power", is.finite(server$power_w), "Server assets", nrow(server)),
    make_row("Current CPU temperature", is.finite(server$cpu_temp_c), "Server assets", nrow(server)),
    make_row("Slurm capacity", is.finite(server$slurm_cpu_total) & server$slurm_cpu_total > 0, "Server assets", nrow(server))
  )
  rbindlist(rows, use.names = TRUE)
}

cops_rd_quality <- function(nodes_dt, coverage, data_generated_at) {
  server <- nodes_dt[retirement_eligible == TRUE]
  nonempty_serial <- server[!is.na(serial) & nzchar(serial)]$serial
  parsed_at <- suppressWarnings(as.POSIXct(data_generated_at, tz = "UTC", format = "%Y-%m-%dT%H:%M:%OSZ"))
  freshness_minutes <- if (is.na(parsed_at)) NA_real_ else as.numeric(difftime(Sys.time(), parsed_at, units = "mins"))
  invalid_pct <- sum(vapply(c("cpu_pct", "memory_pct", "gpu_utilization_pct", "allocation_pct"), function(column) {
    values <- server[[column]]
    sum(is.finite(values) & (values < 0 | values > 100))
  }, numeric(1)))
  invalid_temp <- sum(is.finite(server$cpu_temp_c) & (server$cpu_temp_c < -10 | server$cpu_temp_c > 130))
  findings <- data.table(
    severity = c("High", "High", "Medium", "Medium", "Low"),
    check = c("Decision history", "Commercial lifecycle data", "Inventory completeness", "Telemetry horizon", "Uniqueness and range checks"),
    evidence = c(
      "The merged file is one cross-sectional snapshot; it contains no 90-day utilization or incident history.",
      "Purchase date, warranty/contract end, maintenance cost and replacement cost are absent.",
      sprintf("Server manufacturer, model, serial and BIOS-date coverage range from %.1f%% to %.1f%%.",
              min(coverage[cohort == "Server assets"]$pct, na.rm = TRUE),
              max(coverage[cohort == "Server assets"]$pct, na.rm = TRUE)),
      sprintf("Current CPU utilization is present for %d of %d server assets.", sum(is.finite(server$cpu_pct)), nrow(server)),
      sprintf("Duplicate hostnames: %d; repeated non-empty serials: %d; invalid percentages: %d; invalid CPU temperatures: %d.",
              sum(duplicated(nodes_dt$hostname)), sum(duplicated(nonempty_serial)), invalid_pct, invalid_temp)
    ),
    impact = c(
      "Current load cannot establish persistent underuse, reliability trend, or remaining useful life.",
      "No asset should be approved for retirement or replacement from this report alone.",
      "Scores for incomplete nodes have limited confidence and may change after inventory recovery.",
      "Utilization values describe the collection instant, not demand over time.",
      "Range and identity problems can bias aggregation or conceal duplicated assets."
    ),
    remediation = c(
      "Retain at least 90 days of hourly telemetry, Slurm allocation and incident history.",
      "Join CMDB/procurement, warranty, maintenance and energy-rate data before approval.",
      "Restore SSH/BMC collection and reconcile unassigned cluster records.",
      "Use the current snapshot for triage only; validate candidates against scheduler history.",
      "Resolve duplicate serials and reject invalid sensor values during ingestion."
    )
  )
  list(
    snapshot_freshness_minutes = freshness_minutes,
    duplicate_hostnames = sum(duplicated(nodes_dt$hostname)),
    repeated_serials = sum(duplicated(nonempty_serial)),
    invalid_percentages = invalid_pct,
    invalid_temperatures = invalid_temp,
    findings = findings
  )
}

cops_report_prepare <- function(data, version = "1.0.0", generated_at = NULL) {
  nodes <- data$nodes
  if (is.null(nodes)) nodes <- list()
  meta <- data$meta
  if (is.null(meta)) meta <- list()
  data_generated_at <- cops_rd_first_text(meta$generated_at, generated_at,
                                           format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  generated_at <- cops_rd_first_text(generated_at, format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))

  rows <- lapply(names(nodes), function(hostname) cops_flatten_node(hostname, nodes[[hostname]]))
  nodes_dt <- if (length(rows)) rbindlist(rows, fill = TRUE, use.names = TRUE) else data.table(hostname = character())

  # Infrastructure (SNMP) devices — PDU/switch/UPS metrics ride the merged
  # snapshot's `infrastructure` section and flatten to their own table;
  # they never join nodes_dt/server aggregates.
  infra <- if (is.list(data$infrastructure)) data$infrastructure else list()
  infra_num <- function(rec, name) {
    m <- rec$metrics[[name]]
    if (is.null(m)) return(NA_real_)
    cops_rd_num(if (is.list(m)) m$value else m)
  }
  infra_rows <- lapply(names(infra), function(aid) {
    r <- infra[[aid]]
    if (!is.list(r)) return(NULL)
    data.frame(
      asset_id = cops_rd_text(r$asset_id, aid),
      hostname = cops_rd_text(r$hostname, aid),
      device_class = cops_rd_text(r$device_class, "other_snmp"),
      rack = cops_rd_text(r$rack),
      quality = cops_rd_text(r$quality, "unavailable"),
      snmp_configured = isTRUE(r$snmp_configured),
      snmp_profile = cops_rd_text(r$snmp_profile),
      power_w = infra_num(r, "power.output_watts"),
      input_w = infra_num(r, "power.input_watts"),
      current_a = infra_num(r, "electrical.current_amps"),
      voltage_v = infra_num(r, "electrical.voltage_volts"),
      temp_c = infra_num(r, "temperature.celsius"),
      humidity_pct = infra_num(r, "humidity.percent"),
      capacity_pct = infra_num(r, "power.capacity_used_pct"),
      energy_kwh = infra_num(r, "energy.kwh"),
      collector = cops_rd_text(r$collector, "cops-snmp"),
      collected_at = cops_rd_text(r$collected_at),
      stringsAsFactors = FALSE
    )
  })
  infra_rows <- Filter(Negate(is.null), infra_rows)
  infra_dt <- if (length(infra_rows))
    rbindlist(infra_rows, fill = TRUE, use.names = TRUE) else
    data.table(asset_id = character())

  recs <- if (exists("cops_recommendations_build", mode = "function")) {
    tryCatch(cops_recommendations_build(data), error = function(e) list())
  } else list()
  if (length(recs)) {
    recs_dt <- rbindlist(lapply(recs, as.list), fill = TRUE, use.names = TRUE)
  } else {
    recs_dt <- data.table(severity = character(), category = character(), hostname = character(),
                          finding = character(), evidence = character(), recommendation = character(),
                          source = character(), timestamp = character())
  }
  recs_dt[, severity := factor(toupper(as.character(severity)),
                               levels = c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL"))]
  rec_counts <- recs_dt[, .(rec_count = .N,
                            rec_critical = sum(severity == "CRITICAL", na.rm = TRUE),
                            rec_high = sum(severity == "HIGH", na.rm = TRUE),
                            rec_medium = sum(severity == "MEDIUM", na.rm = TRUE),
                            rec_low = sum(severity == "LOW", na.rm = TRUE)), by = hostname]
  nodes_dt <- merge(nodes_dt, rec_counts, by = "hostname", all.x = TRUE, sort = FALSE)
  for (column in c("rec_count", "rec_critical", "rec_high", "rec_medium", "rec_low")) {
    set(nodes_dt, which(is.na(nodes_dt[[column]])), column, 0L)
  }

  nodes_dt <- cops_report_lifecycle(data, nodes_dt)
  analytics <- cops_report_analytics(list(nodes_dt = nodes_dt))
  if (!is.null(analytics$nodes_dt)) nodes_dt <- analytics$nodes_dt

  rack_dt <- nodes_dt[!is.na(rack) & nzchar(rack), .(
    devices = .N,
    servers = sum(retirement_eligible),
    infrastructure = sum(!retirement_eligible),
    online = sum(power_state == "on", na.rm = TRUE),
    ssh_ok = sum(ssh_reachable, na.rm = TRUE),
    bmc_ok = sum(bmc_reachable, na.rm = TRUE),
    cpu_cores = sum(cpu_cores, na.rm = TRUE),
    memory_total_gb = round(sum(memory_total_mb, na.rm = TRUE) / 1024, 1),
    gpu_count = sum(gpu_count, na.rm = TRUE),
    rec_count = sum(rec_count), rec_critical = sum(rec_critical), rec_high = sum(rec_high),
    rec_medium = sum(rec_medium), rec_low = sum(rec_low)
  ), by = rack]
  rack_dt[, `:=`(online_pct = round(100 * online / pmax(devices, 1), 1),
                 ssh_pct = round(100 * ssh_ok / pmax(devices, 1), 1),
                 bmc_pct = round(100 * bmc_ok / pmax(devices, 1), 1))]

  cluster_dt <- nodes_dt[retirement_eligible == TRUE, .(
    servers = .N,
    online = sum(power_state == "on", na.rm = TRUE),
    ssh_ok = sum(ssh_reachable, na.rm = TRUE),
    bmc_ok = sum(bmc_reachable, na.rm = TRUE),
    cpu_cores = sum(cpu_cores, na.rm = TRUE),
    memory_total_gb = round(sum(memory_total_mb, na.rm = TRUE) / 1024, 1),
    gpu_count = sum(gpu_count, na.rm = TRUE),
    active_jobs = sum(active_jobs, na.rm = TRUE),
    rec_count = sum(rec_count), rec_critical = sum(rec_critical), rec_high = sum(rec_high),
    online_pct = round(100 * sum(power_state == "on", na.rm = TRUE) / .N, 1),
    ssh_pct = round(100 * sum(ssh_reachable, na.rm = TRUE) / .N, 1),
    bmc_pct = round(100 * sum(bmc_reachable, na.rm = TRUE) / .N, 1),
    median_cpu_pct = if (any(is.finite(cpu_pct))) median(cpu_pct, na.rm = TRUE) else NA_real_,
    median_memory_pct = if (any(is.finite(memory_pct))) median(memory_pct, na.rm = TRUE) else NA_real_
  ), by = cluster][order(-servers)]

  coverage <- cops_rd_coverage(nodes_dt)
  quality <- cops_rd_quality(nodes_dt, coverage, data_generated_at)

  list(
    version = version,
    generated_at = generated_at,
    data_generated_at = data_generated_at,
    environment = Sys.getenv("COPS_ENV", "production"),
    node_count = nrow(nodes_dt),
    server_count = sum(nodes_dt$retirement_eligible),
    infrastructure_count = sum(!nodes_dt$retirement_eligible),
    rack_count = uniqueN(nodes_dt$rack[!is.na(nodes_dt$rack)]),
    cluster_count = uniqueN(nodes_dt$cluster[nodes_dt$retirement_eligible]),
    nodes_dt = nodes_dt,
    rack_dt = rack_dt,
    cluster_dt = cluster_dt,
    infra_dt = infra_dt,
    recs_dt = recs_dt,
    coverage = coverage,
    analytics = analytics,
    quality = quality,
    meta = meta
  )
}
