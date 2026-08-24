# =============================================================================
# inventory.R — normalized SSH/BMC/hardware inventory for topology
# =============================================================================

#' Shorten/normalize a vendor string.
ksl_vendor_short <- function(name) {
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
ksl_merge_item <- function(primary, secondary, fields) {
  for (f in fields) {
    if (is.null(primary[[f]]) || (length(primary[[f]]) == 1 && !nzchar(as.character(primary[[f]])))) {
      if (!is.null(secondary[[f]])) primary[[f]] <- secondary[[f]]
    }
  }
  primary
}

#' Build a normalized inventory model from any available sources.
#'
#' Merges SSH-collected inventory with BMC FRU/SDR and existing hardware/OS
#' derived fields.  De-duplicates by socket/locator/pci/name and keeps a
#' `source` vector so the layout renderer can show provenance.
ksl_normalize_inventory <- function(node) {
  if (is.null(node)) node <- list()
  inv <- if (!is.null(node$inventory)) node$inventory else if (!is.null(node$ssh$inventory)) node$ssh$inventory else list()
  bmc <- if (!is.null(node$bmc)) node$bmc else list()
  fru <- if (!is.null(bmc$fru)) bmc$fru else list()
  sdr <- if (!is.null(bmc$sdr)) bmc$sdr else list()
  hw <- if (!is.null(node$hardware)) node$hardware else list()
  os <- if (!is.null(node$os)) node$os else list()
  gpu <- if (!is.null(node$gpu)) node$gpu else list()
  slurm <- if (!is.null(node$slurm)) node$slurm else list()

  # Model-derived counts for fallbacks and verification
  cts <- if (exists("ksl_server_counts", mode = "function")) ksl_server_counts(node) else list(dimms = 4L, fans = 6L, drives = 4L, gpus = 0L, cpus = 1L, psu_info = list())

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
    system <- ksl_merge_item(system, inv$system, names(system))
    system$source <- c(system$source, inv$source)
  }
  # Prefer SSH DMI over /sys dmi and BMC FRU, but fill gaps.
  if (nzchar(ksl_or_empty(hw$manufacturer))) {
    if (!nzchar(system$manufacturer)) system$manufacturer <- hw$manufacturer
    system$source <- c(system$source, "hw")
  }
  if (nzchar(ksl_or_empty(hw$model))) {
    if (!nzchar(system$product_name)) system$product_name <- hw$model
    system$source <- c(system$source, "hw")
  }
  if (nzchar(ksl_or_empty(hw$serial))) {
    if (!nzchar(system$serial)) system$serial <- hw$serial
    system$source <- c(system$source, "hw")
  }
  if (nzchar(ksl_or_empty(hw$bios_version))) {
    if (!nzchar(system$bios_version)) system$bios_version <- hw$bios_version
    system$source <- c(system$source, "hw")
  }
  if (!is.null(fru) && length(fru) > 0) {
    if (!nzchar(system$manufacturer)) system$manufacturer <- ksl_or_empty(fru$manufacturer)
    if (!nzchar(system$product_name)) system$product_name <- ksl_or_empty(fru$product_name)
    if (!nzchar(system$serial)) system$serial <- ksl_or_empty(fru$serial)
    if (!nzchar(system$version)) system$version <- ksl_or_empty(fru$part_number)
    system$source <- c(system$source, "bmc")
  }
  if (nzchar(system$manufacturer)) system$manufacturer <- ksl_vendor_short(system$manufacturer)
  if (!nzchar(system$chassis) && nzchar(system$chassis_type)) system$chassis <- system$chassis_type
  system$source <- unique(system$source)

  # --- processors ------------------------------------------------------------
  processors <- list()
  if (!is.null(inv$processors) && length(inv$processors) > 0) {
    for (p in inv$processors) {
      processors[[length(processors) + 1L]] <- list(
        socket = ksl_or_empty(p$socket),
        manufacturer = ksl_vendor_short(ksl_or_empty(p$manufacturer)),
<<<<<<< HEAD
        architecture = ksl_or_empty(p$architecture),
=======
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
        model = ksl_or_empty(p$model),
        family = ksl_or_empty(p$family),
        physical_cores = as.integer(ksl_or_num(p$physical_cores, NA_integer_)),
        threads = as.integer(ksl_or_num(p$threads, NA_integer_)),
        max_mhz = ksl_or_num(p$max_mhz, NA_real_),
        current_mhz = ksl_or_num(p$current_mhz, NA_real_),
<<<<<<< HEAD
        microcode = ksl_or_empty(p$microcode),
        signature = ksl_or_empty(p$signature),
        voltage = ksl_or_empty(p$voltage),
        cache_l1 = ksl_or_empty(if (nzchar(ksl_or_empty(p$cache_l1))) p$cache_l1 else p$cache_l1d),
        cache_l1i = ksl_or_empty(p$cache_l1i),
        cache_l2 = ksl_or_empty(p$cache_l2),
        cache_l3 = ksl_or_empty(p$cache_l3),
=======
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
        source = ksl_or_empty(inv$source, "ssh")
      )
    }
  }
  if (length(processors) == 0) {
    sockets <- suppressWarnings(as.integer(ksl_or_num(hw$cpu_sockets, 1L)))
    if (is.na(sockets) || sockets < 1) sockets <- 1L
    ncpu <- ksl_or_num(os$ncpu, ksl_or_num(hw$cpu_cores, 1L))
    if (is.na(ncpu) || ncpu < 1) ncpu <- 1L
    cores_per <- as.integer(max(1, round(ncpu / sockets)))
    for (i in seq_len(sockets)) {
      processors[[i]] <- list(
        socket = sprintf("CPU%d", i - 1L),
        manufacturer = "",
        model = ksl_or_empty(hw$cpu_model, "CPU"),
        family = "",
        physical_cores = cores_per,
        threads = cores_per,
        max_mhz = NA_real_,
        current_mhz = NA_real_,
        source = "derived"
      )
    }
  }

  # --- memory ----------------------------------------------------------------
  memory <- list()
  if (!is.null(inv$memory) && length(inv$memory) > 0) {
    for (m in inv$memory) {
      if (is.null(m$locator) || !nzchar(as.character(m$locator))) next
      sz <- suppressWarnings(as.numeric(m$size))
      if (is.null(sz) || length(sz) != 1 || !is.finite(sz) || is.na(sz) || sz <= 0) next
      memory[[length(memory) + 1L]] <- list(
        locator = ksl_or_empty(m$locator),
        bank = ksl_or_empty(m$bank),
        manufacturer = ksl_vendor_short(ksl_or_empty(m$manufacturer)),
        part_number = ksl_or_empty(m$part_number),
<<<<<<< HEAD
        serial = ksl_or_empty(m$serial),
        size = ksl_or_num(m$size, NA_real_),
        speed = ksl_or_num(m$speed, NA_real_),
        configured_speed = ksl_or_num(m$configured_speed, NA_real_),
        configured_voltage = ksl_or_empty(m$configured_voltage),
        rank = ksl_or_empty(m$rank),
        form_factor = ksl_or_empty(m$form_factor),
        type = ksl_or_empty(m$type),
        total_width = ksl_or_num(m$total_width, NA_integer_),
        data_width = ksl_or_num(m$data_width, NA_integer_),
        ecc = if (isTRUE(m$ecc)) "Yes" else if (isFALSE(m$ecc)) "No" else "Unknown",
=======
        size = ksl_or_num(m$size, NA_real_),
        speed = ksl_or_num(m$speed, NA_real_),
        type = ksl_or_empty(m$type),
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
        populated = !is.null(m$populated) && isTRUE(m$populated),
        source = ksl_or_empty(inv$source, "ssh")
      )
    }
  }
  if (length(memory) == 0) {
    total_mb <- ksl_or_num(os$memory_total_mb,
                           ksl_or_num(hw$memory_total_mb,
                                      ksl_or_num(slurm$memory_total_mb, NA_real_)))
    dimms <- as.integer(ksl_or_num(hw$dimm_count, cts$dimms))
    if (is.na(dimms) || dimms < 1) dimms <- 4L
    per <- if (!is.na(total_mb) && total_mb > 0 && dimms > 0) total_mb / dimms else NA_real_
    for (i in seq_len(dimms)) {
      memory[[i]] <- list(
        locator = sprintf("DIMM%d", i),
        bank = "",
        manufacturer = "",
        part_number = "",
        size = per,
        speed = NA_real_,
        type = "",
        populated = NA,
        source = "derived"
      )
    }
  }

  # --- GPUs ------------------------------------------------------------------
  gpus <- list()
  if (!is.null(gpu$devices) && length(gpu$devices) > 0) {
    for (g in gpu$devices) {
      gpus[[length(gpus) + 1L]] <- list(
        index = ksl_or_num(g$index, length(gpus) + 1L),
        name = ksl_or_empty(g$name),
        brand = ksl_vendor_short(ksl_or_empty(g$brand, g$name)),
        pci = ksl_or_empty(g$pci),
        uuid = ksl_or_empty(g$uuid),
        temperature_c = ksl_or_num(g$temperature_c, NA_real_),
        utilization_pct = ksl_or_num(g$utilization_pct, NA_real_),
        power_w = ksl_or_num(g$power_w, NA_real_),
        power_limit_w = ksl_or_num(g$power_limit_w, NA_real_),
        memory_total_mb = ksl_or_num(g$memory_total_mb, NA_real_),
        source = "ssh"
      )
    }
  }
  if (length(gpus) == 0 && !is.null(gpu$gpus) && length(gpu$gpus) > 0) {
    for (g in gpu$gpus) {
      gpus[[length(gpus) + 1L]] <- list(
        index = ksl_or_num(g$index, length(gpus) + 1L),
        name = ksl_or_empty(g$name),
        brand = ksl_vendor_short(ksl_or_empty(g$brand, g$name)),
        pci = ksl_or_empty(g$pci),
        uuid = ksl_or_empty(g$uuid),
        temperature_c = ksl_or_num(g$temperature_c, NA_real_),
        utilization_pct = ksl_or_num(g$utilization_pct, NA_real_),
        power_w = ksl_or_num(g$power_w, NA_real_),
        power_limit_w = ksl_or_num(g$power_limit_w, NA_real_),
        memory_total_mb = ksl_or_num(g$memory_total_mb, NA_real_),
        source = "ssh"
      )
    }
  }

  # --- PSUs ------------------------------------------------------------------
  psu_info <- ksl_psu_info(if (!is.null(sdr$raw)) sdr$raw else "")
  psus <- list()
  if (length(psu_info) > 0 && (is.finite(psu_info[[1L]]$current_a) || is.finite(psu_info[[1L]]$voltage_v))) {
    for (i in seq_along(psu_info)) {
      p <- psu_info[[i]]
      psus[[i]] <- list(index = i,
                        current_a = ksl_or_num(p$current_a, NA_real_),
                        voltage_v = ksl_or_num(p$voltage_v, NA_real_),
                        power_w = ksl_or_num(p$power_w, NA_real_),
                        source = "bmc")
    }
  }
  if (length(psus) == 0) {
    m <- tolower(ksl_or_empty(hw$model, ""))
    n <- 1L
    if (grepl("xe9680|dgxa100|dgx", m)) n <- 6L
    else if (grepl("esc4000", m)) n <- 4L
    else if (grepl("r430|r440|r450|r550|r650|r660|r760|r730|r740|r740xd|r750|r7525", m)) n <- 2L
    for (i in seq_len(n)) {
      psus[[i]] <- list(index = i, current_a = NA_real_, voltage_v = NA_real_,
                        power_w = NA_real_, source = "derived")
    }
  }

  # --- fans ------------------------------------------------------------------
  fans <- list()
  if (!is.null(inv$fans) && length(inv$fans) > 0) {
    for (i in seq_along(inv$fans)) {
      f <- inv$fans[[i]]
      fans[[i]] <- list(index = i,
                        name = ksl_or_empty(f$name),
                        rpm = ksl_or_num(f$rpm, NA_real_),
                        source = ksl_or_empty(inv$source, "ssh"))
    }
  } else {
    fan_groups <- if (exists("ksl_fan_groups", mode = "function")) {
      ksl_fan_groups(if (!is.null(bmc$fans)) bmc$fans else list())
    } else NULL
    if (is.null(fan_groups) || length(fan_groups) == 0) {
      fan_groups <- lapply(seq_len(as.integer(ksl_or_num(cts$fans, 6L))),
                           function(i) list(idx = i, a = NA_real_, b = NA_real_))
    }
    for (i in seq_along(fan_groups)) {
      g <- fan_groups[[i]]
      rpm <- if (is.finite(g$a)) g$a else if (is.finite(g$b)) g$b else NA_real_
      fans[[i]] <- list(index = g$idx,
                        name = if (nzchar(ksl_or_empty(g$name))) g$name else sprintf("FAN%d", g$idx),
                        rpm = rpm,
                        source = "bmc")
    }
  }

  # --- drives ----------------------------------------------------------------
  drives <- list()
  if (!is.null(inv$drives) && length(inv$drives) > 0) {
    for (d in inv$drives) {
      drives[[length(drives) + 1L]] <- list(
        name = ksl_or_empty(d$name),
        size = ksl_or_empty(d$size),
<<<<<<< HEAD
        size_gb = ksl_or_num(d$size_gb, ksl_size_to_gb(ksl_or_empty(d$size))),
        model = ksl_or_empty(d$model),
        type = ksl_or_empty(d$type),
        state = ksl_or_empty(d$state),
        media = ksl_or_empty(d$media),
        protocol = ksl_or_empty(d$protocol),
        serial = ksl_or_empty(d$serial),
        vendor = ksl_or_empty(d$vendor),
=======
        model = ksl_or_empty(d$model),
        type = ksl_or_empty(d$type),
        state = ksl_or_empty(d$state),
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
        source = ksl_or_empty(inv$source, "ssh")
      )
    }
  }
  if (length(drives) == 0) {
    n <- as.integer(ksl_or_num(hw$drive_count, cts$drives))
    if (is.na(n) || n < 1) n <- 4L
    for (i in seq_len(n)) {
      drives[[i]] <- list(name = paste0("sd", letters[i]), size = "", model = "",
                          type = "disk", state = "", source = "derived")
    }
  }

  # --- NICs ------------------------------------------------------------------
  nics <- list()
  if (!is.null(inv$nics) && length(inv$nics) > 0) {
    for (n in inv$nics) {
      ipv4 <- ksl_or_empty(n$ipv4, "")
      if (is.character(n$ipv4) && length(n$ipv4) > 0) ipv4 <- n$ipv4[1]
      ipv6 <- ksl_or_empty(n$ipv6, "")
      if (is.character(n$ipv6) && length(n$ipv6) > 0) ipv6 <- n$ipv6[1]
      nics[[length(nics) + 1L]] <- list(
        name = ksl_or_empty(n$name),
        mac = ksl_or_empty(n$mac),
        speed = ksl_or_num(n$speed, NA_real_),
        vendor = ksl_vendor_short(ksl_or_empty(n$vendor)),
        model = ksl_or_empty(n$model),
        link_state = ksl_or_empty(n$link_state, ksl_or_empty(n$state)),
        duplex = ksl_or_empty(n$duplex),
        link_detected = isTRUE(n$link_detected),
        driver = ksl_or_empty(n$driver),
        firmware_version = ksl_or_empty(n$firmware_version),
        bus_info = ksl_or_empty(n$bus_info),
        ipv4 = ipv4,
        ipv6 = ipv6,
        subnet = ksl_or_empty(n$subnet, ipv4),
        gateway = ksl_or_empty(n$gateway, ""),
        is_uplink = isTRUE(n$is_uplink),
        mtu = ksl_or_num(n$mtu, NA_real_),
        source = ksl_or_empty(inv$source, "ssh")
      )
    }
  }

  # --- PCIe ------------------------------------------------------------------
  pcie <- list()
  if (!is.null(inv$pcie) && length(inv$pcie) > 0) {
    for (p in inv$pcie) {
      pcie[[length(pcie) + 1L]] <- list(
        pci_address = ksl_or_empty(p$pci_address),
        class = ksl_or_empty(p$class),
        vendor = ksl_vendor_short(ksl_or_empty(p$vendor)),
        device = ksl_or_empty(p$device),
        slot = ksl_or_empty(p$slot),
        source = ksl_or_empty(inv$source, "ssh")
      )
    }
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

  list(system = system, processors = processors, memory = memory,
       gpus = gpus, psus = psus, fans = fans, drives = drives,
<<<<<<< HEAD
       nics = nics, pcie = pcie, controllers = controllers,
       raid_arrays = if (!is.null(inv$raid_arrays)) inv$raid_arrays else list())
=======
       nics = nics, pcie = pcie, controllers = controllers)
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
}

# Helper: return string or default.
ksl_or_empty <- function(x, default = "") {
  if (is.null(x) || length(x) == 0) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (length(x) == 0 || is.na(x[1])) return(default)
  as.character(x[1])
}

ksl_or_num <- function(x, default = NA_real_) {
  if (is.null(x) || length(x) == 0) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  v <- suppressWarnings(as.numeric(x[1]))
  if (length(v) == 0 || is.na(v)) default else v
}
