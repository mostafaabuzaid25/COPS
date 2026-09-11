# R/metric_registry.R — Dynamic metric extraction and registry for rule builder
#
# Builds a metadata-driven catalog of rule-capable metrics from the current
# COPS snapshot.  Preserves the raw snapshot schema and only adds a normalized
# view on top.

# Standalone rule-engine tests do not load the full Shiny stack; make sure
# the safe app cache helpers are available.
if (!exists("cops_app_cache_get", mode = "function")) {
  cache_path <- if (file.exists("R/cache.R")) "R/cache.R" else if (file.exists(file.path("..", "R", "cache.R"))) file.path("..", "R", "cache.R") else file.path("..", "..", "R", "cache.R")
  source(cache_path)
}

# Hardcoded base metrics for structural fields and common derived values.
# These are always available and have well-known snapshot paths.
COPS_RULE_METRICS <- list(
  list(id = "cpu_temp_max_c",   label = "CPU Temperature (max)",  unit = "C",   category = "Temperature", path = c("bmc", "cpu_temp_max_c", "value"), data_type = "numeric"),
  list(id = "inlet_temp_c",     label = "Inlet Temperature",        unit = "C",   category = "Temperature", path = c("bmc", "inlet_temp_c", "value"), data_type = "numeric"),
  list(id = "power_w",          label = "Node Power",               unit = "W",   category = "Power",       path = c("bmc", "power_w", "value"), data_type = "numeric"),
  list(id = "cpu_pct",          label = "CPU Utilization",          unit = "%",   category = "CPU",         path = c("os", "cpu_pct", "value"), data_type = "numeric"),
  list(id = "memory_pct",       label = "Memory Utilization",       unit = "%",   category = "Memory",      path = c("os", "memory_pct", "value"), data_type = "numeric"),
  list(id = "memory_available_mb", label = "Memory Available",      unit = "MB",  category = "Memory",      path = c("os", "memory_available_mb"), data_type = "numeric"),
  list(id = "load_1",           label = "Load Average (1m)",        unit = "",    category = "CPU",         path = c("os", "load_1"), data_type = "numeric"),
  list(id = "load_5",           label = "Load Average (5m)",        unit = "",    category = "CPU",         path = c("os", "load_5"), data_type = "numeric"),
  list(id = "load_15",          label = "Load Average (15m)",       unit = "",    category = "CPU",         path = c("os", "load_15"), data_type = "numeric"),
  list(id = "ssh_status",       label = "SSH Status",               unit = "",    category = "Availability",path = c("ssh_status"), data_type = "state"),
  list(id = "bmc_status",       label = "BMC Status",               unit = "",    category = "Availability",path = c("bmc", "status"), data_type = "state"),
  list(id = "power_state",      label = "Power State",              unit = "",    category = "Availability",path = c("power"), data_type = "state"),
  list(id = "slurm_state",      label = "Slurm State",              unit = "",    category = "Slurm",       path = c("slurm", "state"), data_type = "state"),
  list(id = "snapshot_age_min", label = "Snapshot Age",             unit = "min", category = "Collection",  path = NULL, data_type = "numeric"),
  list(id = "filesystem_used_pct", label = "Filesystem Utilization (max)", unit = "%", category = "Storage", path = NULL, data_type = "numeric", extractor = "filesystem_max", per_component = "mount"),
  list(id = "disk_health",      label = "Disk Health",              unit = "",    category = "Storage", path = c("storage", "health"), data_type = "state"),
  # GPU aggregate fields are normalized by collect.R. Keep these definitions in
  # lock-step with that schema; rules must never guess at legacy field names.
  list(id = "gpu_temp",         label = "GPU Temperature (max)",    unit = "C",   category = "GPU", path = c("gpu", "temperature_max_c"), data_type = "numeric"),
  list(id = "gpu_util",         label = "GPU Utilization (max)",    unit = "%",   category = "GPU", path = c("gpu", "utilization_max_pct"), data_type = "numeric"),
  list(id = "gpu_mem_util",     label = "GPU Memory Utilization (max)", unit = "%", category = "GPU", path = NULL, data_type = "numeric", extractor = "gpu_memory_max"),
  list(id = "gpu_power",        label = "GPU Power (total)",        unit = "W",   category = "GPU", path = c("gpu", "power_total_w"), data_type = "numeric"),
  list(id = "dimm_temp",        label = "DIMM Temperature",         unit = "C",   category = "Memory", path = c("memory", "dimm_temp"), data_type = "numeric", per_component = "dimm_label"),
  list(id = "sel_count",        label = "SEL Count",                unit = "",    category = "SEL", path = c("bmc", "sel", "count"), data_type = "numeric"),
  list(id = "interface_state",  label = "Interface State",          unit = "",    category = "Network", path = c("network", "interface_state"), data_type = "state", per_component = "interface"),
  list(id = "psu_status",       label = "PSU Status",               unit = "",    category = "Power", path = c("bmc", "psu", "status"), data_type = "state", per_component = "psu_id"),
  list(id = "psu_power",        label = "PSU Power",                unit = "W",   category = "Power", path = c("bmc", "psu", "power"), data_type = "numeric", per_component = "psu_id"),
  # Qualitative roll-ups — one scalar per node so operators can alert on
  # "any PSU missing", "fan stopped", "hottest sensor" without enumerating
  # every component name in the rule.
  list(id = "health_state",     label = "Node Health",              unit = "",    category = "Availability", path = c("health", "state"), data_type = "state"),
  list(id = "consistency_ok",   label = "Source Consistency",       unit = "",    category = "Collection",   path = c("consistency", "ok"), data_type = "state"),
  list(id = "sensor_temp_max_c", label = "Hottest Sensor",          unit = "C",   category = "Temperature",  path = NULL, extractor = "sensor_temp_max", source = "ipmi", data_type = "numeric"),
  list(id = "fan_min_rpm",      label = "Fan RPM (min)",            unit = "RPM", category = "Fan",          path = NULL, extractor = "fan_min_rpm", source = "ipmi", data_type = "numeric"),
  list(id = "fan_count",        label = "Fans Reporting",           unit = "",    category = "Fan",          path = NULL, extractor = "fan_count", source = "ipmi", data_type = "numeric"),
  list(id = "psu_present",      label = "PSUs Present",             unit = "",    category = "Power",        path = NULL, extractor = "psu_present", source = "ipmi", data_type = "numeric"),
  list(id = "psu_faults",       label = "PSU Faults",               unit = "",    category = "Power",        path = NULL, extractor = "psu_faults", source = "ipmi", data_type = "numeric"),
  list(id = "active_jobs",      label = "Active Jobs",              unit = "",    category = "Slurm",        path = c("slurm", "active_jobs"), data_type = "numeric"),
  list(id = "slurm_cpu_alloc_pct", label = "Slurm CPU Allocated",   unit = "%",   category = "Slurm",        path = NULL, extractor = "slurm_cpu_alloc_pct", source = "slurm", data_type = "numeric"),
  list(id = "ncpu",             label = "CPU Cores",                unit = "",    category = "CPU",          path = c("os", "ncpu"), data_type = "numeric"),
  list(id = "nic_down_count",   label = "NICs Down",                unit = "",    category = "Network",      path = NULL, extractor = "nic_down_count", source = "ssh", data_type = "numeric"),
  list(id = "drive_faults",     label = "Drives Not Running",       unit = "",    category = "Storage",      path = NULL, extractor = "drive_faults", source = "ssh", data_type = "numeric"),
  list(id = "raid_degraded",    label = "RAID Arrays Degraded",     unit = "",    category = "Storage",      path = NULL, extractor = "raid_degraded", source = "ssh", data_type = "numeric")
)

# Fast, high-signal catalog for the rule editor. Opening a rule must not scan
# every sensor, NIC, filesystem, and GPU device across the data center.
COPS_RULE_OVERVIEW_METRIC_GROUPS <- list(
  "Availability & Collection" = c(
    "ssh_status", "bmc_status", "power_state", "health_state", "consistency_ok", "snapshot_age_min"
  ),
  "Slurm" = c(
    "slurm_state", "active_jobs", "slurm_cpu_alloc_pct"
  ),
  "Thermal & Power" = c(
    "cpu_temp_max_c", "inlet_temp_c", "sensor_temp_max_c", "power_w",
    "fan_min_rpm", "fan_count", "psu_present", "psu_faults"
  ),
  "Workload & Capacity" = c(
    "cpu_pct", "memory_pct", "memory_available_mb", "load_1", "ncpu"
  ),
  "GPU" = c(
    "gpu_temp", "gpu_util", "gpu_mem_util", "gpu_power"
  ),
  "Network & Storage" = c(
    "filesystem_used_pct", "sel_count", "nic_down_count", "drive_faults", "raid_degraded"
  )
)

cops_rule_overview_metric_choices <- function(selected = NULL, selected_label = NULL) {
  by_id <- setNames(COPS_RULE_METRICS,
                    vapply(COPS_RULE_METRICS, function(metric) metric$id, ""))
  choices <- lapply(COPS_RULE_OVERVIEW_METRIC_GROUPS, function(ids) {
    ids <- ids[ids %in% names(by_id)]
    setNames(ids, vapply(ids, function(id) by_id[[id]]$label, ""))
  })
  choices <- choices[lengths(choices) > 0]

  selected <- cops_or_dash(selected, "")
  included <- unname(unlist(choices, use.names = FALSE))
  if (nzchar(selected)) {
    if (selected %in% included) {
      if (nzchar(cops_or_dash(selected_label, ""))) {
        for (g in names(choices)) {
          if (selected %in% choices[[g]]) {
            names(choices[[g]])[choices[[g]] == selected] <- selected_label
            break
          }
        }
      }
    } else {
      definition <- cops_rule_metric_def(selected, COPS_RULE_METRICS)
      label <- if (nzchar(cops_or_dash(selected_label, ""))) selected_label else if (is.null(definition)) selected else definition$label
      choices <- c(list("Existing Rule Metric" = setNames(selected, label)), choices)
    }
  }
  choices
}

#' Build a complete metric registry from a COPS snapshot.
#' Returns a list of metric definitions (same shape as COPS_RULE_METRICS).
cops_metric_registry <- function(data) {
  if (is.null(data) || is.null(data$nodes)) return(COPS_RULE_METRICS)

  # Cache the expensive per-snapshot build by snapshot timestamp. This is
  # read-only data: the registry for a given snapshot never changes.
  version <- cops_or_dash(data$meta$generated_at, "")
  if (!nzchar(version)) version <- paste0("n_", length(data$nodes))
  cached <- cops_app_cache_get("metric_registry", version)
  if (!is.null(cached)) return(cached)

  reg <- COPS_RULE_METRICS
  seen <- vapply(reg, function(m) m$id, "")
  nodes <- data$nodes

  # Extract per-node metrics from the snapshot.
  for (hostname in names(nodes)) {
    node <- nodes[[hostname]]

    # BMC dynamic sensors from bmc$sensors$temperatures, voltages, fans.
    if (!is.null(node$bmc$sensors)) {
      if (!is.null(node$bmc$sensors$temperatures)) {
        for (s in node$bmc$sensors$temperatures) {
          if (is.list(s) && !is.null(s$name)) {
            mid <- cops_metric_id("bmc.sensor.", s$name)
            if (!(mid %in% seen)) {
              seen <- c(seen, mid)
              reg <- c(reg, list(list(
                id = mid,
                label = paste0("BMC Sensor: ", s$name),
                unit = cops_or_dash(s$unit, "C"),
                category = "Temperature",
                path = c("bmc", "sensors", "temperatures", s$name, "value"),
                data_type = "numeric",
                per_component = s$name
              )))
            }
          }
        }
      }
      if (!is.null(node$bmc$sensors$voltage)) {
        for (s in node$bmc$sensors$voltage) {
          if (is.list(s) && !is.null(s$name)) {
            mid <- cops_metric_id("bmc.voltage.", s$name)
            if (!(mid %in% seen)) {
              seen <- c(seen, mid)
              reg <- c(reg, list(list(
                id = mid,
                label = paste0("BMC Voltage: ", s$name),
                unit = cops_or_dash(s$unit, "V"),
                category = "Voltage",
                path = c("bmc", "sensors", "voltage", s$name, "value"),
                data_type = "numeric",
                per_component = s$name
              )))
            }
          }
        }
      }
      if (!is.null(node$bmc$sensors$fans)) {
        for (s in node$bmc$sensors$fans) {
          if (is.list(s) && !is.null(s$name)) {
            mid <- cops_metric_id("bmc.fan.", s$name)
            if (!(mid %in% seen)) {
              seen <- c(seen, mid)
              reg <- c(reg, list(list(
                id = mid,
                label = paste0("BMC Fan: ", s$name),
                unit = cops_or_dash(s$unit, "RPM"),
                category = "Fan",
                path = c("bmc", "sensors", "fans", s$name, "value"),
                data_type = "numeric",
                per_component = s$name
              )))
            }
          }
        }
      }
    }

    # Filesystem per-mountpoint. The collector emits `mount` and a percentage
    # string such as "31%"; do not manufacture paths that do not exist.
    if (!is.null(node$filesystems) && is.list(node$filesystems)) {
      for (fs in node$filesystems) {
        mount <- cops_or_dash(fs$mount, fs$mountpoint %||% "")
        if (is.list(fs) && nzchar(mount)) {
          mid <- cops_metric_id("fs.used_pct.", mount)
          if (!(mid %in% seen)) {
            seen <- c(seen, mid)
            reg <- c(reg, list(list(
              id = mid,
              label = paste0("Filesystem ", mount, " used"),
              unit = "%",
              category = "Storage",
              path = NULL,
              extractor = "filesystem_mount",
              component = mount,
              data_type = "numeric",
              per_component = mount
            )))
          }
        }
      }
    }

    # GPU per-device metrics. Devices live below gpu$devices and are indexed;
    # the previous registry iterated aggregate fields and therefore exposed
    # choices that could never return data.
    devices <- node$gpu$devices %||% list()
    if (is.list(devices) && length(devices) > 0) {
      for (g in devices) {
        if (!is.list(g)) next
        gindex <- cops_or_dash(g$index, "")
        if (!nzchar(gindex)) next
        fields <- c(
          temperature_c = "temperature",
          utilization_pct = "utilization",
          utilization_memory_pct = "memory_utilization",
          power_w = "power"
        )
        for (field in names(fields)) {
          mid <- paste0("gpu.", fields[[field]], ".", gindex)
          if (!(mid %in% seen) && !is.null(g[[field]])) {
            seen <- c(seen, mid)
            unit <- switch(field, temperature_c = "C", utilization_pct = "%",
                           utilization_memory_pct = "%", power_w = "W", "")
            reg <- c(reg, list(list(
              id = mid,
              label = paste0("GPU ", gindex, " ", gsub("_", " ", fields[[field]])),
              unit = unit,
              category = "GPU",
              path = NULL,
              extractor = "gpu_device",
              component = gindex,
              field = field,
              data_type = "numeric",
              per_component = paste0("GPU ", gindex)
            )))
          }
        }
      }
    }

    # Network interfaces.
    if (!is.null(node$network) && is.list(node$network)) {
      for (iname in names(node$network)) {
        nic <- node$network[[iname]]
        if (!is.list(nic)) next
        for (field in c("operstate", "carrier", "rx_errors", "tx_errors", "rx_dropped", "tx_dropped")) {
          if (!is.null(nic[[field]])) {
            mid <- paste0("nic.", field, ".", iname)
            if (!(mid %in% seen)) {
              seen <- c(seen, mid)
              reg <- c(reg, list(list(
                id = mid,
                label = paste0("NIC ", iname, " ", field),
                unit = if (field %in% c("rx_errors", "tx_errors", "rx_dropped", "tx_dropped")) "count" else "",
                category = "Network",
                path = c("network", iname, field),
                data_type = if (field == "operstate") "state" else "numeric",
                per_component = iname
              )))
            }
          }
        }
      }
    }
  }

  cops_app_cache_set("metric_registry", reg, version)
  reg
}

#' Stable, filesystem-friendly metric id from a prefix and label.
cops_metric_id <- function(prefix, label) {
  safe <- gsub("[^A-Za-z0-9_-]", "_", as.character(label))
  safe <- gsub("__+", "_", safe)
  safe <- gsub("^_+|_+$", "", safe)
  paste0(prefix, tolower(safe))
}

#' Look up a metric definition in a registry (or the global fallback).
cops_rule_metric_def <- function(metric_id, reg = COPS_RULE_METRICS) {
  for (m in reg) if (identical(m$id, metric_id)) return(m)
  for (m in COPS_RULE_METRICS) if (identical(m$id, metric_id)) return(m)
  NULL
}

#' Extract metrics whose values are stored in collector arrays rather than at a
#' single path. Every result is scalar so one node always produces one rule row.
cops_rule_extract_special <- function(node, def) {
  kind <- cops_or_dash(def$extractor, "")
  numeric_value <- function(x) {
    if (is.null(x) || length(x) == 0) return(NA_real_)
    suppressWarnings(as.numeric(gsub("%", "", as.character(x[1]), fixed = TRUE)))
  }
  result <- function(value) {
    value <- suppressWarnings(as.numeric(value)[1])
    if (!is.finite(value)) {
      list(value = NA_real_, raw = NA_character_, unit = def$unit, status = "not_collected")
    } else {
      list(value = value, raw = as.character(value), unit = def$unit, status = "ok")
    }
  }

  if (identical(kind, "gpu_memory_max")) {
    devices <- node$gpu$devices %||% list()
    values <- vapply(devices, function(g) numeric_value(g$utilization_memory_pct), numeric(1))
    return(result(if (any(is.finite(values))) max(values[is.finite(values)]) else NA_real_))
  }
  if (identical(kind, "gpu_device")) {
    devices <- node$gpu$devices %||% list()
    wanted <- cops_or_dash(def$component, "")
    matched <- Filter(function(g) identical(cops_or_dash(g$index, ""), wanted), devices)
    if (length(matched) == 0) return(result(NA_real_))
    return(result(numeric_value(matched[[1]][[def$field]])))
  }
  if (identical(kind, "filesystem_max")) {
    filesystems <- node$filesystems %||% list()
    values <- vapply(filesystems, function(fs) numeric_value(fs$percent %||% fs$used_pct), numeric(1))
    return(result(if (any(is.finite(values))) max(values[is.finite(values)]) else NA_real_))
  }
  if (identical(kind, "filesystem_mount")) {
    filesystems <- node$filesystems %||% list()
    wanted <- cops_or_dash(def$component, "")
    matched <- Filter(function(fs) identical(cops_or_dash(fs$mount, fs$mountpoint %||% ""), wanted), filesystems)
    if (length(matched) == 0) return(result(NA_real_))
    return(result(numeric_value(matched[[1]]$percent %||% matched[[1]]$used_pct)))
  }
  if (identical(kind, "sensor_temp_max")) {
    temps <- node$bmc$sensors$temperatures %||% node$bmc$temperatures %||% list()
    values <- vapply(temps, function(t) numeric_value(t$value %||% t$value_c), numeric(1))
    return(result(if (any(is.finite(values))) max(values[is.finite(values)]) else NA_real_))
  }
  if (identical(kind, "fan_min_rpm") || identical(kind, "fan_count")) {
    fans <- node$bmc$fans %||% node$bmc$sdr$fans %||% list()
    values <- vapply(fans, function(f) numeric_value(f$rpm), numeric(1))
    values <- values[is.finite(values)]
    if (identical(kind, "fan_count")) return(result(length(values)))
    return(result(if (length(values)) min(values) else NA_real_))
  }
  if (identical(kind, "psu_present") || identical(kind, "psu_faults")) {
    # Discrete PSU scan (`sdr type "power supply"`): name | hex | status | entity | reading
    raw <- cops_or_dash(node$bmc$psu$raw, "")
    lines <- if (nzchar(raw)) trimws(strsplit(raw, "\n", fixed = TRUE)[[1]]) else character(0)
    lines <- lines[grepl("status\\s*\\|", lines, ignore.case = TRUE)]
    if (identical(kind, "psu_present")) {
      n <- sum(vapply(lines, function(l) {
        f <- tolower(trimws(strsplit(l, "\\|", perl = TRUE)[[1]]))
        length(f) >= 4 && any(grepl("presence detected|fully redundant|enabled", f))
      }, logical(1)))
      return(result(n))
    }
    n <- sum(vapply(lines, function(l) {
      f <- tolower(trimws(strsplit(l, "\\|", perl = TRUE)[[1]]))
      length(f) >= 3 && !(f[3] %in% c("ok", ""))
    }, logical(1)))
    return(result(n))
  }
  if (identical(kind, "slurm_cpu_alloc_pct")) {
    alloc <- numeric_value(node$slurm$cpu_allocated)
    total <- numeric_value(node$slurm$cpu_total)
    return(result(if (is.finite(alloc) && is.finite(total) && total > 0) 100 * alloc / total else NA_real_))
  }
  if (identical(kind, "nic_down_count")) {
    nics <- node$inventory$nics %||% list()
    n <- sum(vapply(nics, function(nic) {
      if (!is.list(nic)) return(FALSE)
      st <- tolower(cops_or_dash(nic$state, ""))
      if (nzchar(st)) return(!st %in% c("up", "unknown", "connected"))
      identical(nic$link_detected, FALSE)
    }, logical(1)))
    return(result(n))
  }
  if (identical(kind, "drive_faults")) {
    drives <- node$inventory$drives %||% list()
    n <- sum(vapply(drives, function(drv) {
      st <- tolower(cops_or_dash(if (is.list(drv)) drv$state else "", ""))
      nzchar(st) && !st %in% c("running", "ok", "active", "online")
    }, logical(1)))
    return(result(n))
  }
  if (identical(kind, "raid_degraded")) {
    arrays <- node$inventory$raid_arrays %||% list()
    n <- sum(vapply(arrays, function(a) {
      st <- tolower(cops_or_dash(if (is.list(a)) a$state else "", ""))
      nzchar(st) && !st %in% c("active", "clean", "optimal")
    }, logical(1)))
    return(result(n))
  }
  result(NA_real_)
}

#' Extract a scalar metric value from a node snapshot.
cops_rule_extract_metric <- function(node, metric_id, nodes = NULL, meta = NULL, reg = COPS_RULE_METRICS) {
  def <- cops_rule_metric_def(metric_id, reg)
  if (is.null(def)) return(list(value = NA, raw = NA, unit = "", status = "unknown"))

  # Last-known telemetry remains in the snapshot for diagnosis, but stale or
  # failed source records must never be evaluated as current rule input.
  root <- as.character((def$path %||% character())[1])
  source_name <- if (root %in% c("bmc")) "ipmi" else
    if (root %in% c("gpu", "os", "filesystems", "hardware", "network", "inventory")) "ssh" else
    if (root %in% c("slurm", "jobs")) "slurm" else
    cops_or_dash(def$source, "")
  if (nzchar(source_name) && !is.null(node$sources[[source_name]])) {
    source_state <- cops_or_dash(node$sources[[source_name]]$state, "missing")
    if (!identical(source_state, "collected")) {
      return(list(value = NA, raw = NA, unit = def$unit, status = source_state))
    }
  }

  if (nzchar(cops_or_dash(def$extractor, ""))) {
    return(cops_rule_extract_special(node, def))
  }

  if (identical(metric_id, "snapshot_age_min")) {
    if (is.null(meta) || is.null(meta$generated_at)) {
      return(list(value = NA, raw = NA, unit = "min", status = "not_collected"))
    }
    ts <- tryCatch(as.POSIXct(meta$generated_at, tz = "UTC"), error = function(e) NULL)
    if (is.null(ts)) return(list(value = NA, raw = NA, unit = "min", status = "not_collected"))
    age <- as.numeric(difftime(Sys.time(), ts, units = "mins"))
    return(list(value = age, raw = age, unit = "min", status = "ok"))
  }

  # Walk the path.  If a path segment is a component dimension and is found
  # as a named child, descend; otherwise return the named field if it exists.
  val <- node
  for (p in def$path %||% character()) {
    if (is.null(val)) break
    if (is.list(val) && !is.null(val[[p]])) {
      val <- val[[p]]
    } else if (is.character(val) && length(val) == 1) {
      val <- val
    } else {
      val <- NULL
      break
    }
  }

  # If the result is a structured object {value, unit, status}, extract value.
  if (is.list(val) && !is.null(val$value)) {
    unit <- if (!is.null(val$unit)) as.character(val$unit) else def$unit
    raw <- as.numeric(suppressWarnings(as.character(val$value)))
    if (is.na(raw)) raw <- as.character(val$value)
    status <- if (!is.null(val$status)) as.character(val$status) else "ok"
    return(list(value = raw, raw = as.character(val$value), unit = unit, status = status))
  }

  # If the result is a string/numeric, return it.
  if (is.character(val) || is.numeric(val) || is.integer(val) || is.logical(val)) {
    raw <- as.character(val[1])
    num <- suppressWarnings(as.numeric(raw))
    return(list(value = if (!is.na(num)) num else raw, raw = raw, unit = def$unit, status = "ok"))
  }

  list(value = NA, raw = NA, unit = def$unit, status = "not_collected")
}

#' Flatten registry into grouped selectInput choices.
cops_rule_metric_choices <- function(reg = COPS_RULE_METRICS) {
  cats <- unique(vapply(reg, function(m) m$category %||% "General", ""))
  opts <- list()
  for (c in cats) {
    ms <- Filter(function(m) identical(m$category %||% "General", c), reg)
    if (length(ms) == 0) next
    vals <- vapply(ms, function(m) m$id, "")
    labs <- vapply(ms, function(m) m$label %||% m$id, "")
    opts[[c]] <- setNames(vals, labs)
  }
  opts
}
