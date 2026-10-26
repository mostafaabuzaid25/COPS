# =============================================================================
# inventory.R — normalized SSH/BMC/hardware inventory for topology
# =============================================================================

# Inventory is also sourced directly by standalone topology/report tests and
# maintenance scripts, before collect.R has installed its compatibility
# helpers.  Keep this scalar extractor local and guarded so those entry points
# do not depend on the full application source order.
if (!exists("cops_or_empty", mode = "function")) {
  cops_or_empty <- function(x, default = "") {
    if (is.null(x) || length(x) == 0L) return(default)
    if (is.list(x)) {
      value <- x[["value", exact = TRUE]]
      if (is.null(value)) return(default)
      x <- value
    }
    if (length(x) == 0L || is.list(x)) return(default)
    value <- as.character(x[[1L]])
    if (is.na(value) || !nzchar(value)) default else value
  }
}
if (!exists("cops_or_num", mode = "function")) {
  cops_or_num <- function(x, default = NA_real_) {
    if (is.null(x) || length(x) == 0L) return(default)
    if (is.list(x)) {
      value <- x[["value", exact = TRUE]]
      if (is.null(value)) return(default)
      x <- value
    }
    if (length(x) == 0L || is.list(x)) return(default)
    value <- suppressWarnings(as.numeric(x[[1L]]))
    if (length(value) == 0L || is.na(value) || !is.finite(value)) default else value
  }
}

#' Shorten/normalize a vendor string.
cops_vendor_short <- function(name) {
  if (is.null(name) || length(name) == 0) return("")
  n <- trimws(as.character(name[1]))
  if (!nzchar(n)) return("")
  m <- tolower(n)
  if (grepl("dell", m)) return("Dell")
  if (grepl("intel", m)) return("Intel")
  if (grepl("\\bamd\\b", m)) return("AMD")
  if (grepl("supermicro", m)) return("Supermicro")
  if (grepl("nvidia", m)) return("NVIDIA")
  if (grepl("asustek|asus", m)) return("ASUS")
  if (grepl("samsung", m)) return("Samsung")
  if (grepl("micron", m)) return("Micron")
  if (grepl("hynix", m)) return("SK Hynix")
  if (grepl("seagate", m)) return("Seagate")
  if (grepl("wdc\\b|western digital", m)) return("WDC")
  if (grepl("toshiba", m)) return("Toshiba")
  if (grepl("micron", m)) return("Micron")
  if (grepl("crucial", m)) return("Crucial")
  # Generic cleanup for "Inc.", "Corp.", etc.
  n <- gsub(",?\\s+(Inc\\.?|Corp\\.?|Corporation|Ltd\\.?|Limited|LLC|Co\\.?)", "", n, ignore.case = TRUE)
  n <- trimws(gsub("\\s+", " ", n))
  n
}

#' Normalize a single list item, giving priority to `primary` and merging
#' `secondary` only where a primary value is missing.
cops_merge_item <- function(primary, secondary, fields) {
  for (f in fields) {
    if (is.null(primary[[f]]) || (length(primary[[f]]) == 1 && !nzchar(as.character(primary[[f]])))) {
      if (!is.null(secondary[[f]])) primary[[f]] <- secondary[[f]]
    }
  }
  primary
}

#' Build a normalized inventory model from any available sources.
#'
#' Merges agent-collected inventory with FRU/SDR hardware and existing
#' hardware/OS data.  Only real (live agent/OOB-collected) items are returned in
#' the component lists;
#' model-derived capacity estimates are kept under `capacity` so the UI can
#' render them separately and never present a model default as live telemetry.
cops_normalize_inventory <- function(node) {
  if (is.null(node)) node <- list()
  inv <- if (!is.null(node$inventory)) node$inventory else list()
  bmc <- if (!is.null(node$bmc)) node$bmc else list()
  fru <- if (!is.null(bmc$fru)) bmc$fru else list()
  sdr <- if (!is.null(bmc$sdr)) bmc$sdr else list()
  hw <- if (!is.null(node$hardware)) node$hardware else list()
  os <- if (!is.null(node$os)) node$os else list()
  gpu <- if (!is.null(node$gpu)) node$gpu else list()
  slurm <- if (!is.null(node$slurm)) node$slurm else list()

  # Model-derived counts are for capacity/capability only, never live data.
  cts <- if (exists("cops_server_counts", mode = "function")) cops_server_counts(node) else list(dimms = 4L, fans = 6L, drives = 4L, gpus = 0L, cpus = 1L, psu_info = list(), n_fans = 6L, psus = 1L, cores_per_socket = 1L)
  if (is.null(cts$dimms)) cts$dimms <- 4L
  if (is.null(cts$n_fans)) cts$n_fans <- 6L
  if (is.null(cts$drives)) cts$drives <- 4L
  if (is.null(cts$gpus)) cts$gpus <- 0L
  if (is.null(cts$cpus)) cts$cpus <- 1L
  if (is.null(cts$psus)) cts$psus <- 1L
  if (is.null(cts$cores_per_socket)) cts$cores_per_socket <- 1L

  # Convenience container for derived capacity values.
  capacity <- list()

  # --- system ---------------------------------------------------------------
  system <- list(
    manufacturer = "",
    product_name = "",
    version = "",
    serial = "",
    chassis = "",
    chassis_type = "",
    bios_vendor = "",
    bios_version = "",
    source = character(0)
  )
  if (!is.null(inv$system) && length(inv$system) > 0) {
    system <- cops_merge_item(system, inv$system, names(system))
    system$source <- c(system$source, inv$source)
  }
  # Prefer SSH DMI over /sys dmi and BMC FRU, but fill gaps.
  if (nzchar(cops_or_empty(hw$manufacturer))) {
    if (!nzchar(system$manufacturer)) system$manufacturer <- hw$manufacturer
    system$source <- c(system$source, "hw")
  }
  if (nzchar(cops_or_empty(hw$model))) {
    if (!nzchar(system$product_name)) system$product_name <- hw$model
    system$source <- c(system$source, "hw")
  }
  if (nzchar(cops_or_empty(hw$serial))) {
    if (!nzchar(system$serial)) system$serial <- hw$serial
    system$source <- c(system$source, "hw")
  }
  if (nzchar(cops_or_empty(hw$bios_version))) {
    if (!nzchar(system$bios_version)) system$bios_version <- hw$bios_version
    system$source <- c(system$source, "hw")
  }
  if (!is.null(fru) && length(fru) > 0) {
    if (!nzchar(system$manufacturer)) system$manufacturer <- cops_or_empty(fru$manufacturer)
    if (!nzchar(system$product_name)) system$product_name <- cops_or_empty(fru$product_name)
    if (!nzchar(system$serial)) system$serial <- cops_or_empty(fru$serial)
    if (!nzchar(system$version)) system$version <- cops_or_empty(fru$part_number)
    system$source <- c(system$source, "bmc")
  }
  if (nzchar(system$manufacturer)) system$manufacturer <- cops_vendor_short(system$manufacturer)
  if (!nzchar(system$chassis) && nzchar(system$chassis_type)) system$chassis <- system$chassis_type
  system$source <- unique(system$source)

  # --- processors ------------------------------------------------------------
  processors <- list()
  if (!is.null(inv$processors) && length(inv$processors) > 0) {
    for (p in inv$processors) {
      processors[[length(processors) + 1L]] <- list(
        socket = cops_or_empty(p$socket),
        manufacturer = cops_vendor_short(cops_or_empty(p$manufacturer)),
        architecture = cops_or_empty(p$architecture),
        model = cops_or_empty(p$model),
        family = cops_or_empty(p$family),
        physical_cores = as.integer(cops_or_num(p$physical_cores, NA_integer_)),
        threads = as.integer(cops_or_num(p$threads, NA_integer_)),
        max_mhz = cops_or_num(p$max_mhz, NA_real_),
        current_mhz = cops_or_num(p$current_mhz, NA_real_),
        microcode = cops_or_empty(p$microcode),
        signature = cops_or_empty(p$signature),
        voltage = cops_or_empty(p$voltage),
        cache_l1 = cops_or_empty(if (nzchar(cops_or_empty(p$cache_l1))) p$cache_l1 else p$cache_l1d),
        cache_l1i = cops_or_empty(p$cache_l1i),
        cache_l2 = cops_or_empty(p$cache_l2),
        cache_l3 = cops_or_empty(p$cache_l3),
        source = cops_or_empty(inv$source, "ssh")
      )
    }
  }
  if (length(processors) == 0) {
    capacity$processors <- list(
      count = as.integer(cts$cpus),
      cores = as.integer(max(1, cts$cores_per_socket)),
      model = cops_or_empty(hw$cpu_model, "CPU"),
      source = "derived"
    )
  } else {
    capacity$processors <- list(
      count = length(processors),
      cores = as.integer(round(median(vapply(processors, function(p) cops_or_num(p$physical_cores, 1L), numeric(1)), na.rm = TRUE))),
      model = if (length(processors) > 0) cops_or_empty(processors[[1]]$model, "CPU") else "CPU",
      source = "live"
    )
  }

  # --- memory ----------------------------------------------------------------
  memory <- list()
  if (!is.null(inv$memory) && length(inv$memory) > 0) {
    for (m in inv$memory) {
      if (is.null(m$locator) || !nzchar(as.character(m$locator))) next
      sz <- suppressWarnings(as.numeric(m$size))
      if (is.null(sz) || length(sz) != 1 || !is.finite(sz) || is.na(sz) || sz <= 0) next
      memory[[length(memory) + 1L]] <- list(
        locator = cops_or_empty(m$locator),
        bank = cops_or_empty(m$bank),
        manufacturer = cops_vendor_short(cops_or_empty(m$manufacturer)),
        part_number = cops_or_empty(m$part_number),
        serial = cops_or_empty(m$serial),
        size = cops_or_num(m$size, NA_real_),
        speed = cops_or_num(m$speed, NA_real_),
        configured_speed = cops_or_num(m$configured_speed, NA_real_),
        configured_voltage = cops_or_empty(m$configured_voltage),
        rank = cops_or_empty(m$rank),
        form_factor = cops_or_empty(m$form_factor),
        type = cops_or_empty(m$type),
        total_width = cops_or_num(m$total_width, NA_integer_),
        data_width = cops_or_num(m$data_width, NA_integer_),
        ecc = if (isTRUE(m$ecc)) "Yes" else if (isFALSE(m$ecc)) "No" else "Unknown",
        populated = !is.null(m$populated) && isTRUE(m$populated),
        source = cops_or_empty(inv$source, "ssh")
      )
    }
  }
  if (length(memory) == 0) {
    total_mb <- cops_or_num(os$memory_total_mb,
                           cops_or_num(hw$memory_total_mb,
                                      cops_or_num(slurm$memory_total_mb, NA_real_)))
    dimms <- as.integer(cops_or_num(hw$dimm_count, cts$dimms))
    if (is.na(dimms) || dimms < 1) dimms <- 4L
    per <- if (!is.na(total_mb) && total_mb > 0 && dimms > 0) total_mb / dimms else NA_real_
    capacity$memory <- list(count = dimms, total_mb = total_mb, per_mb = per, source = "derived")
  } else {
    total_mb <- sum(vapply(memory, function(m) cops_or_num(m$size, 0), numeric(1)), na.rm = TRUE)
    capacity$memory <- list(count = length(memory), total_mb = total_mb,
                           per_mb = if (length(memory) > 0) total_mb / length(memory) else NA_real_,
                           source = cops_or_empty(inv$source, "ssh"))
  }

  # --- GPUs ------------------------------------------------------------------
  gpus <- list()
  if (!is.null(gpu$devices) && length(gpu$devices) > 0) {
    for (g in gpu$devices) {
      gpus[[length(gpus) + 1L]] <- list(
        index = cops_or_num(g$index, length(gpus) + 1L),
        name = cops_or_empty(g$name),
        brand = cops_vendor_short(cops_or_empty(g$brand, g$name)),
        pci = cops_or_empty(g$pci),
        uuid = cops_or_empty(g$uuid),
        temperature_c = cops_or_num(g$temperature_c, NA_real_),
        utilization_pct = cops_or_num(g$utilization_pct, NA_real_),
        power_w = cops_or_num(g$power_w, NA_real_),
        power_limit_w = cops_or_num(g$power_limit_w, NA_real_),
        memory_total_mb = cops_or_num(g$memory_total_mb, NA_real_),
        source = "ssh"
      )
    }
  }
  if (length(gpus) == 0 && !is.null(gpu$gpus) && length(gpu$gpus) > 0) {
    for (g in gpu$gpus) {
      gpus[[length(gpus) + 1L]] <- list(
        index = cops_or_num(g$index, length(gpus) + 1L),
        name = cops_or_empty(g$name),
        brand = cops_vendor_short(cops_or_empty(g$brand, g$name)),
        pci = cops_or_empty(g$pci),
        uuid = cops_or_empty(g$uuid),
        temperature_c = cops_or_num(g$temperature_c, NA_real_),
        utilization_pct = cops_or_num(g$utilization_pct, NA_real_),
        power_w = cops_or_num(g$power_w, NA_real_),
        power_limit_w = cops_or_num(g$power_limit_w, NA_real_),
        memory_total_mb = cops_or_num(g$memory_total_mb, NA_real_),
        source = "ssh"
      )
    }
  }
  if (length(gpus) == 0) {
    capacity$gpus <- list(count = as.integer(cts$gpus), source = "derived")
  } else {
    capacity$gpus <- list(count = length(gpus), source = "ssh")
  }

  # --- PSUs ------------------------------------------------------------------
  psu_info <- if (!is.null(cts$psu_info)) cts$psu_info else {
    tp <- cops_psu_info_typed(
      units = if (is.list(bmc$psu)) bmc$psu$units else NULL,
      sensors = if (is.list(sdr)) sdr$sensors else NULL,
      fru_devices = if (is.list(fru)) fru$devices else NULL)
    if (length(tp)) tp else cops_psu_info(if (!is.null(sdr$raw)) sdr$raw else "")
  }
  psus <- list()
  psu_live <- length(psu_info) > 0 && any(vapply(psu_info, function(p) {
    any(is.finite(c(cops_or_num(p$current_a, NA_real_),
                    cops_or_num(p$voltage_v, NA_real_),
                    cops_or_num(p$power_w, NA_real_),
                    cops_or_num(p$temperature_c, NA_real_)))) ||
      # Discrete-only platforms: presence + health without numeric sensors.
      isTRUE(p$present) || !identical(cops_or_empty(p$health, "unknown"), "unknown")
  }, logical(1)))
  if (psu_live) {
    for (i in seq_along(psu_info)) {
      p <- psu_info[[i]]
      psus[[i]] <- list(index = i,
                        current_a = cops_or_num(p$current_a, NA_real_),
                        voltage_v = cops_or_num(p$voltage_v, NA_real_),
                        power_w = cops_or_num(p$power_w, NA_real_),
                        temperature_c = cops_or_num(p$temperature_c, NA_real_),
                        health = cops_or_empty(p$health, "unknown"),
                        state = cops_or_empty(p$state, "unknown"),
                        present = if (is.null(p$present)) NA else isTRUE(p$present),
                        source = "bmc")
    }
  }
  if (length(psus) == 0) {
    n <- as.integer(cts$psus)
    if (is.na(n) || n < 1) n <- 1L
    capacity$psus <- list(count = n, source = "derived")
  } else {
    capacity$psus <- list(count = length(psus), source = "bmc")
  }

  # --- fans ------------------------------------------------------------------
  fans <- list()
  if (!is.null(inv$fans) && length(inv$fans) > 0) {
    for (i in seq_along(inv$fans)) {
      f <- inv$fans[[i]]
      fans[[i]] <- list(index = i,
                        name = cops_or_empty(f$name),
                        rpm = cops_or_num(f$rpm, NA_real_),
                        source = cops_or_empty(inv$source, "ssh"))
    }
    capacity$fans <- list(count = length(fans), source = cops_or_empty(inv$source, "ssh"))
  } else if (!is.null(cts$fan_groups) && length(cts$fan_groups) > 0) {
    fan_groups <- cts$fan_groups
    for (i in seq_along(fan_groups)) {
      g <- fan_groups[[i]]
      rpm <- if (is.finite(g$a)) g$a else if (is.finite(g$b)) g$b else NA_real_
      fans[[i]] <- list(index = g$idx,
                        name = if (nzchar(cops_or_empty(g$name))) g$name else sprintf("FAN%d", g$idx),
                        rpm = rpm,
                        source = "bmc")
    }
    capacity$fans <- list(count = length(fans), source = "bmc")
  } else {
    n <- as.integer(cops_or_num(cts$n_fans, 6L))
    if (is.na(n) || n < 1) n <- 6L
    capacity$fans <- list(count = n, source = "derived")
  }

  # --- drives ----------------------------------------------------------------
  drives <- list()
  if (!is.null(inv$drives) && length(inv$drives) > 0) {
    for (d in inv$drives) {
      drives[[length(drives) + 1L]] <- list(
        name = cops_or_empty(d$name),
        size = cops_or_empty(d$size),
        size_gb = cops_or_num(d$size_gb, cops_size_to_gb(cops_or_empty(d$size))),
        model = cops_or_empty(d$model),
        type = cops_or_empty(d$type),
        state = cops_or_empty(d$state),
        media = cops_or_empty(d$media),
        protocol = cops_or_empty(d$protocol),
        serial = cops_or_empty(d$serial),
        vendor = cops_or_empty(d$vendor),
        source = cops_or_empty(inv$source, "ssh")
      )
    }
  }
  if (length(drives) == 0) {
    n <- as.integer(cops_or_num(hw$drive_count, cts$drives))
    if (is.na(n) || n < 1) n <- 4L
    capacity$drives <- list(count = n, source = "derived")
  } else {
    capacity$drives <- list(count = length(drives), source = cops_or_empty(inv$source, "ssh"))
  }

  # --- NICs ------------------------------------------------------------------
  nics <- list()
  if (!is.null(inv$nics) && length(inv$nics) > 0) {
    for (n in inv$nics) {
      ipv4 <- cops_or_empty(n$ipv4, "")
      if (is.character(n$ipv4) && length(n$ipv4) > 0) ipv4 <- n$ipv4[1]
      ipv6 <- cops_or_empty(n$ipv6, "")
      if (is.character(n$ipv6) && length(n$ipv6) > 0) ipv6 <- n$ipv6[1]
      nics[[length(nics) + 1L]] <- list(
        name = cops_or_empty(n$name),
        mac = cops_or_empty(n$mac),
        speed = cops_or_num(n$speed, NA_real_),
        vendor = cops_vendor_short(cops_or_empty(n$vendor)),
        model = cops_or_empty(n$model),
        link_state = cops_or_empty(n$link_state, cops_or_empty(n$state)),
        duplex = cops_or_empty(n$duplex),
        link_detected = isTRUE(n$link_detected),
        driver = cops_or_empty(n$driver),
        firmware_version = cops_or_empty(n$firmware_version),
        bus_info = cops_or_empty(n$bus_info),
        ipv4 = ipv4,
        ipv6 = ipv6,
        subnet = cops_or_empty(n$subnet, ipv4),
        gateway = cops_or_empty(n$gateway, ""),
        is_uplink = isTRUE(n$is_uplink),
        mtu = cops_or_num(n$mtu, NA_real_),
        source = cops_or_empty(inv$source, "ssh")
      )
    }
    capacity$nics <- list(count = length(nics), source = cops_or_empty(inv$source, "ssh"))
  } else {
    capacity$nics <- list(count = 0L, source = "derived")
  }

  # --- PCIe ------------------------------------------------------------------
  pcie <- list()
  if (!is.null(inv$pcie) && length(inv$pcie) > 0) {
    for (p in inv$pcie) {
      pcie[[length(pcie) + 1L]] <- list(
        pci_address = cops_or_empty(p$pci_address),
        class = cops_or_empty(p$class),
        vendor = cops_vendor_short(cops_or_empty(p$vendor)),
        device = cops_or_empty(p$device),
        slot = cops_or_empty(p$slot),
        source = cops_or_empty(inv$source, "ssh")
      )
    }
    capacity$pcie <- list(count = length(pcie), source = cops_or_empty(inv$source, "ssh"))
  } else {
    capacity$pcie <- list(count = length(pcie), source = "derived")
  }

  # --- controllers -----------------------------------------------------------
  controllers <- list()
  for (p in pcie) {
    if (grepl("(RAID|SATA|SAS|Non-Volatile|SCSI| Fibre|NVMe)", p$class, ignore.case = TRUE)) {
      controllers[[length(controllers) + 1L]] <- list(
        type = "storage", name = paste(p$vendor, p$device),
        vendor = p$vendor, device = p$device, source = p$source
      )
    } else if (grepl("(Ethernet|Network)", p$class, ignore.case = TRUE)) {
      controllers[[length(controllers) + 1L]] <- list(
        type = "network", name = paste(p$vendor, p$device),
        vendor = p$vendor, device = p$device, source = p$source
      )
    }
  }

  # If nothing at all is known, even system capacity is unknown/derived.
  if (length(capacity) == 0) {
    capacity <- list(
      processors = list(count = as.integer(cts$cpus), source = "derived"),
      memory = list(count = as.integer(cts$dimms), source = "derived"),
      gpus = list(count = as.integer(cts$gpus), source = "derived"),
      psus = list(count = as.integer(cts$psus), source = "derived"),
      fans = list(count = as.integer(cops_or_num(cts$n_fans, 6L)), source = "derived"),
      drives = list(count = as.integer(cts$drives), source = "derived"),
      nics = list(count = 0L, source = "derived"),
      pcie = list(count = 0L, source = "derived")
    )
  }

  out <- list(system = system, processors = processors, memory = memory,
              gpus = gpus, psus = psus, fans = fans, drives = drives,
              nics = nics, pcie = pcie, controllers = controllers,
              raid_arrays = if (!is.null(inv$raid_arrays)) inv$raid_arrays else list(),
              capacity = capacity)
  out$consistency <- cops_check_inventory_consistency(node, out)
  out
}

# Helper: return string or default.
# Compare independent source counts for the same node and emit warnings when
# they disagree. This is a diagnostic layer: it never rewrites source data.
cops_check_inventory_consistency <- function(node, inv = NULL) {
  if (is.null(node)) node <- list()
  slurm <- if (!is.null(node$slurm)) node$slurm else list()
  os <- if (!is.null(node$os)) node$os else list()
  gpu <- if (!is.null(node$gpu)) node$gpu else list()
  hardware <- if (!is.null(node$hardware)) node$hardware else list()
  inventory <- if (!is.null(node$inventory)) node$inventory else list()

  warnings <- character(0)

  # GPU count: SSH/Inventory vs Slurm GRES
  ssh_gpu <- NA_integer_
  if (!is.null(inv) && !is.null(inv$capacity$gpus) &&
      is.finite(inv$capacity$gpus$count)) {
    ssh_gpu <- as.integer(inv$capacity$gpus$count)
  } else if (!is.null(gpu$count) && is.finite(cops_or_num(gpu$count, NA_real_))) {
    ssh_gpu <- as.integer(cops_or_num(gpu$count, NA_real_))
  } else if (!is.null(inventory$gpus) && length(inventory$gpus) > 0) {
    ssh_gpu <- as.integer(length(inventory$gpus))
  }
  slurm_gpu <- if (!is.null(slurm$gpu_total) && is.finite(slurm$gpu_total))
    as.integer(slurm$gpu_total) else NA_integer_
  if (!is.na(ssh_gpu) && !is.na(slurm_gpu) && ssh_gpu != slurm_gpu) {
    warnings <- c(warnings, sprintf(
      "GPU count mismatch: SSH/Inventory=%d, Slurm GRES=%d", ssh_gpu, slurm_gpu))
  }

  # CPU core count: SSH/Inventory vs Slurm CPUTot
  ssh_cpu <- NA_integer_
  if (!is.null(inv) && !is.null(inv$capacity$processors) &&
      is.finite(inv$capacity$processors$count) &&
      is.finite(inv$capacity$processors$cores)) {
    ssh_cpu <- as.integer(inv$capacity$processors$count * inv$capacity$processors$cores)
  } else if (!is.null(inventory$processors) && length(inventory$processors) > 0) {
    cores <- vapply(inventory$processors, function(x) {
      as.integer(cops_or_num(x$physical_cores, NA_real_))
    }, integer(1))
    if (any(!is.na(cores))) ssh_cpu <- as.integer(sum(cores, na.rm = TRUE))
  } else {
    ncpu <- cops_or_num(os$ncpu, NA_real_)
    if (is.finite(ncpu)) ssh_cpu <- as.integer(ncpu)
  }
  slurm_cpu <- if (!is.null(slurm$cpu_total) && is.finite(slurm$cpu_total))
    as.integer(slurm$cpu_total) else NA_integer_
  if (!is.na(ssh_cpu) && !is.na(slurm_cpu) && ssh_cpu != slurm_cpu) {
    warnings <- c(warnings, sprintf(
      "CPU count mismatch: SSH/Inventory=%d, Slurm CPUTot=%d", ssh_cpu, slurm_cpu))
  }

  # Memory total: DIMM sum vs OS vs Slurm memory_total_mb
  dimm_mb <- NA_real_
  if (!is.null(inv) && !is.null(inv$capacity$memory)) {
    dimm_mb <- cops_or_num(inv$capacity$memory$total_mb, NA_real_)
  } else if (!is.null(inventory$memory) && length(inventory$memory) > 0) {
    sizes <- vapply(inventory$memory, function(x) cops_or_num(x$size, NA_real_), numeric(1))
    if (any(is.finite(sizes))) dimm_mb <- sum(sizes, na.rm = TRUE)
  } else if (!is.null(hardware$memory_mb$total)) {
    dimm_mb <- cops_or_num(hardware$memory_mb$total, NA_real_)
  }
  os_mem <- cops_or_num(os$memory_total_mb, NA_real_)
  slurm_mem <- cops_or_num(slurm$memory_total_mb, NA_real_)

  mems <- list(ssh = dimm_mb, os = os_mem, slurm = slurm_mem)
  present <- vapply(mems, function(x) is.finite(x) && x > 0, logical(1))
  mems <- mems[present]
  if (length(mems) >= 2L) {
    vals <- unlist(mems, use.names = FALSE)
    min_v <- min(vals)
    max_v <- max(vals)
    diff_v <- max_v - min_v
    if (diff_v > 1024 && (diff_v / max_v) > 0.05) {
      details <- paste(vapply(seq_along(mems), function(i) {
        sprintf("%s=%.0fMB", names(mems)[i], mems[[i]])
      }, character(1)), collapse = " ")
      warnings <- c(warnings, paste("Memory total mismatch:", details))
    }
  }

  list(ok = length(warnings) == 0L, warnings = warnings)
}
