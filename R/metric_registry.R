# R/metric_registry.R — Dynamic metric extraction and registry for rule builder
#
# Builds a metadata-driven catalog of rule-capable metrics from the current
# COPS snapshot.  Preserves the raw snapshot schema and only adds a normalized
# view on top.

# Standalone rule-engine tests do not load the full Shiny stack; make sure
# the safe app cache helpers are available.
if (!exists("cops_app_cache_get", mode = "function")) {
  cache_path <- if (file.exists("R/cache.R")) "R/cache.R" else file.path("..", "R", "cache.R")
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
  list(id = "filesystem_used_pct", label = "Filesystem Utilization", unit = "%", category = "Storage", path = c("filesystems", "used_pct"), data_type = "numeric", per_component = "mountpoint"),
  list(id = "disk_health",      label = "Disk Health",              unit = "",    category = "Storage", path = c("storage", "health"), data_type = "state"),
  list(id = "gpu_temp",         label = "GPU Temperature",          unit = "C",   category = "GPU", path = c("gpu", "temperature"), data_type = "numeric", per_component = "gpu_id"),
  list(id = "gpu_util",         label = "GPU Utilization",          unit = "%",   category = "GPU", path = c("gpu", "utilization"), data_type = "numeric", per_component = "gpu_id"),
  list(id = "gpu_mem_util",     label = "GPU Memory Utilization",   unit = "%",   category = "GPU", path = c("gpu", "memory_util"), data_type = "numeric", per_component = "gpu_id"),
  list(id = "gpu_power",        label = "GPU Power",                unit = "W",   category = "GPU", path = c("gpu", "power"), data_type = "numeric", per_component = "gpu_id"),
  list(id = "dimm_temp",        label = "DIMM Temperature",         unit = "C",   category = "Memory", path = c("memory", "dimm_temp"), data_type = "numeric", per_component = "dimm_label"),
  list(id = "sel_count",        label = "SEL Count",                unit = "",    category = "SEL", path = c("bmc", "sel", "count"), data_type = "numeric"),
  list(id = "interface_state",  label = "Interface State",          unit = "",    category = "Network", path = c("network", "interface_state"), data_type = "state", per_component = "interface"),
  list(id = "psu_status",       label = "PSU Status",               unit = "",    category = "Power", path = c("bmc", "psu", "status"), data_type = "state", per_component = "psu_id"),
  list(id = "psu_power",        label = "PSU Power",                unit = "W",   category = "Power", path = c("bmc", "psu", "power"), data_type = "numeric", per_component = "psu_id")
)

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

    # Filesystem per-mountpoint.
    if (!is.null(node$filesystems) && is.list(node$filesystems)) {
      for (fs in node$filesystems) {
        if (is.list(fs) && !is.null(fs$mountpoint)) {
          mid <- cops_metric_id("fs.used_pct.", fs$mountpoint)
          if (!(mid %in% seen)) {
            seen <- c(seen, mid)
            reg <- c(reg, list(list(
              id = mid,
              label = paste0("FS: ", fs$mountpoint, " used %"),
              unit = "%",
              category = "Storage",
              path = c("filesystems", fs$mountpoint, "used_pct"),
              data_type = "numeric",
              per_component = fs$mountpoint
            )))
          }
        }
      }
    }

    # GPU per-gpu.
    if (!is.null(node$gpu) && is.list(node$gpu) && length(node$gpu) > 0) {
      for (gname in names(node$gpu)) {
        g <- node$gpu[[gname]]
        if (!is.list(g)) next
        for (field in c("temperature", "utilization", "memory_util", "power")) {
          mid <- paste0("gpu.", field, ".", gname)
          if (!(mid %in% seen) && !is.null(g[[field]])) {
            seen <- c(seen, mid)
            unit <- switch(field, temperature = "C", utilization = "%", memory_util = "%", power = "W", "")
            reg <- c(reg, list(list(
              id = mid,
              label = paste0("GPU ", gname, " ", field),
              unit = unit,
              category = "GPU",
              path = c("gpu", gname, field),
              data_type = "numeric",
              per_component = gname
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

#' Build a long-form metric data frame from a snapshot.
cops_metric_registry_df <- function(data) {
  reg <- cops_metric_registry(data)
  nodes <- if (is.null(data$nodes)) list() else data$nodes

  # Cache the long-form data frame by snapshot timestamp; it is read-only for a
  # given snapshot. The value columns will only change when the snapshot changes.
  version <- cops_or_dash(data$meta$generated_at, "")
  if (!nzchar(version)) version <- paste0("n_", length(nodes))
  cached <- cops_app_cache_get("metric_registry_df", version)
  if (!is.null(cached)) return(cached)

  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  rows <- list()

  for (hostname in names(nodes)) {
    node <- nodes[[hostname]]
    for (m in reg) {
      v <- cops_rule_extract_metric(node, m$id, nodes, data$meta, reg)
      if (is.null(v$raw) || is.na(v$raw)) next
      rows <- c(rows, list(data.frame(
        metric_id = m$id,
        display_name = m$label,
        category = m$category,
        source = paste(m$path, collapse = "."),
        component = cops_or_dash(m$per_component, ""),
        value = v$raw,
        unit = v$unit,
        hostname = hostname,
        rule_capable = "Yes",
        stringsAsFactors = FALSE
      )))
    }
  }

  if (length(rows) == 0) return(data.frame(
    metric_id = character(0), display_name = character(0), category = character(0),
    source = character(0), component = character(0), value = character(0),
    unit = character(0), hostname = character(0), rule_capable = character(0),
    stringsAsFactors = FALSE
  ))

  df <- do.call(rbind, rows)
  cops_app_cache_set("metric_registry_df", df, version)
  df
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

#' Extract a scalar metric value from a node snapshot.
cops_rule_extract_metric <- function(node, metric_id, nodes = NULL, meta = NULL, reg = COPS_RULE_METRICS) {
  def <- cops_rule_metric_def(metric_id, reg)
  if (is.null(def)) return(list(value = NA, raw = NA, unit = "", status = "unknown"))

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
  for (p in def$path) {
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
    raw <- as.character(val)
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
