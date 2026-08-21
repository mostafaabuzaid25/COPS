# =============================================================================
# topology.R — brand-aware, zone-based physical server diagram
#
# Five clean vertical zones: Storage, Cooling, Compute, Service/I/O, Power.
# Components are placed explicitly so nothing overlaps and no lines intersect.
# All live SDR data (fan RPM, CPU temp, power, inlet/exhaust) is mapped.
# =============================================================================

ksl_topology_or <- function(x, y = "") {
  if (is.null(x) || length(x) == 0) return(y)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (length(x) == 0 || is.na(x[1])) return(y)
  trimws(as.character(x[1]))
}

ksl_topology_num <- function(x, default = 0) {
  if (is.null(x)) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  v <- suppressWarnings(as.numeric(x[1]))
  if (length(v) == 0 || is.na(v)) default else v
}

ksl_brand_color <- function(manufacturer, model = "") {
  man <- tolower(ksl_topology_or(manufacturer, ""))
  mod <- tolower(ksl_topology_or(model, ""))
  if (grepl("dell", man) || grepl("poweredge", mod)) return("#007DB8")
  if (grepl("supermicro", man) || grepl("supermicro|ssg-", mod)) return("#00A651")
  if (grepl("nvidia", man) || grepl("dgx", mod))     return("#76B900")
  if (grepl("asustek|asus", man) || grepl("esc4000", mod)) return("#00539B")
  "#6c757d"
}

ksl_u_height <- function(model) {
  m <- tolower(gsub("\\s+", "", model, perl = TRUE))
  if (grepl("r430|r440|r450|r550|r630|r650|r660|r660xs|r6725|c4140", m)) return(1L)
  if (grepl("r730|r740|r760|r760xs|r760xa|r750|r7525|r740xd", m)) return(2L)
  if (grepl("xe9680|esc4000|dgxa100|dgx", m)) return(4L)
  "1L"
}

# ---------------------------------------------------------------------------
# SDR parsing
# ---------------------------------------------------------------------------

ksl_sdr_numeric <- function(raw, pattern, default = NA_real_) {
  if (is.null(raw) || !nzchar(as.character(raw[1]))) return(default)
  text <- as.character(raw[1])
  lines <- strsplit(text, "\n", fixed = TRUE)[[1]]
  hits <- grep(pattern, lines, perl = TRUE, value = TRUE)
  if (length(hits) == 0) return(default)
  parts <- strsplit(hits[1], "\\|", perl = TRUE)[[1]]
  if (length(parts) < 2) return(default)
  value <- trimws(parts[2])
  nums <- regmatches(value, gregexpr("[0-9]+\\.?[0-9]*", value, perl = TRUE))[[1]]
  if (length(nums) == 0) return(default)
  v <- suppressWarnings(as.numeric(nums[1]))
  if (length(v) && is.finite(v)) v else default
}

ksl_psu_info <- function(sdr_raw) {
  psus <- list()
  for (i in 1:6) {
    cur <- ksl_sdr_numeric(sdr_raw, paste0("^Current ", i, "\\s*\\|"))
    if (!is.finite(cur)) break
    vol <- ksl_sdr_numeric(sdr_raw, paste0("^Voltage ", i, "\\s*\\|"))
    pwr <- if (is.finite(cur) && is.finite(vol)) cur * vol else NA_real_
    psus[[i]] <- list(current_a = cur, voltage_v = vol, power_w = pwr)
  }
  if (length(psus) == 0) psus <- list(list(current_a = NA_real_, voltage_v = NA_real_, power_w = NA_real_))
  psus
}

ksl_fan_groups <- function(fans) {
  if (is.null(fans) || length(fans) == 0) return(NULL)
  groups <- list()
  for (f in fans) {
    nm <- ksl_topology_or(f$name, "")
    m <- regmatches(nm, regexec("Fan([0-9]+)([A-Z])", nm, perl = TRUE))[[1]]
    if (length(m) < 3) next
    idx <- as.integer(m[2])
    side <- m[3]
    if (is.na(idx)) next
    key <- as.character(idx)
    if (is.null(groups[[key]])) groups[[key]] <- list(idx = idx, a = NA_real_, b = NA_real_)
    v <- suppressWarnings(as.numeric(ksl_topology_or(f$rpm, NA)))
    if (side == "A") groups[[key]]$a <- v
    if (side == "B") groups[[key]]$b <- v
  }
  if (length(groups) == 0) return(NULL)
  keep <- !vapply(groups, is.null, logical(1))
  groups <- groups[keep]
  if (length(groups) == 0) return(NULL)
  groups[order(vapply(groups, function(g) g$idx, integer(1)))]
}

# ---------------------------------------------------------------------------
# Color helpers
# ---------------------------------------------------------------------------

ksl_temp_color <- function(c) {
  if (!is.finite(c)) return("#6c757d")
  if (c >= 85) "#f85149" else if (c >= 70) "#f0883e" else "#3fb950"
}

ksl_fan_color <- function(rpm) {
  if (!is.finite(rpm)) return("#6c757d")
  if (rpm >= 14000) "#f85149" else if (rpm >= 10000) "#f0883e" else "#58a6ff"
}

# ---------------------------------------------------------------------------
# SVG helpers
# ---------------------------------------------------------------------------

ksl_text <- function(x, y, label, size = "10px", fill = "#c9d1d9",
                     anchor = "middle", weight = "normal") {
  shiny::tags$text(x = x, y = y, fill = fill, "font-size" = size,
                   "font-weight" = weight, "text-anchor" = anchor,
                   "dominant-baseline" = "middle", "font-family" = "sans-serif",
                   label)
}

ksl_rect <- function(x, y, w, h, rx = 4, fill = "#21262d", stroke = "#30363d",
                     stroke_width = 1, class = "") {
  shiny::tags$rect(x = x, y = y, width = w, height = h, rx = rx,
                   fill = fill, stroke = stroke, "stroke-width" = stroke_width,
                   class = class)
}

ksl_zone_box <- function(name, x, y, w, h, brand) {
  children <- list(
    ksl_rect(x, y, w, h, rx = 8, fill = "#0d1117", stroke = brand, stroke_width = 2,
             class = "ksl-topo-zone"),
    ksl_text(x + w / 2, y + 18, name, size = "11px", fill = brand, weight = "bold"),
    shiny::tags$line(x1 = x + 10, y1 = y + 28, x2 = x + w - 10, y2 = y + 28,
                     stroke = brand, "stroke-width" = 1, opacity = 0.4)
  )
  do.call(shiny::tags$g, children)
}

ksl_fan_g <- function(x, y, d, idx, rpm_a, rpm_b) {
  r <- d / 2
  cx <- x + r
  cy <- y + r
  main <- if (is.finite(rpm_a)) rpm_a else if (is.finite(rpm_b)) rpm_b else NA_real_
  fill <- ksl_fan_color(main)
  val <- paste0(if (is.finite(rpm_a)) paste0("A:", rpm_a) else "",
                if (is.finite(rpm_a) && is.finite(rpm_b)) " / " else "",
                if (is.finite(rpm_b)) paste0("B:", rpm_b) else "")
  if (!nzchar(val)) val <- "no rpm"
  children <- list(
    shiny::tags$circle(cx = cx, cy = cy, r = r - 2, fill = fill,
                       stroke = "#8b949e", "stroke-width" = 1),
    shiny::tags$line(x1 = cx - r + 4, y1 = cy, x2 = cx + r - 4, y2 = cy,
                     stroke = "#0d1117", "stroke-width" = 2),
    shiny::tags$line(x1 = cx, y1 = cy - r + 4, x2 = cx, y2 = cy + r - 4,
                     stroke = "#0d1117", "stroke-width" = 2),
    ksl_text(cx, cy - r - 10, paste0("FAN ", idx), size = "9px", weight = "bold"),
    ksl_text(cx, cy + r + 10, val, size = "8px")
  )
  do.call(shiny::tags$g, children)
}

ksl_cpu_g <- function(x, y, w, h, idx, temp) {
  fill <- ksl_temp_color(temp)
  children <- list(
    ksl_rect(x, y, w, h, rx = 4, fill = fill, stroke = "#8b949e", stroke_width = 1),
    ksl_rect(x + w * 0.2, y + h * 0.2, w * 0.6, h * 0.6,
             rx = 2, fill = "#0d1117", stroke = "#30363d"),
    ksl_text(x + w / 2, y + h / 2, paste0("CPU", idx), size = "10px", weight = "bold"),
    if (is.finite(temp)) ksl_text(x + w / 2, y + h / 2 + 14,
                                  paste0(round(temp, 0), "C"), size = "9px") else NULL
  )
  do.call(shiny::tags$g, children)
}

ksl_dimms_g <- function(x, y, n, w, h) {
  if (n <= 0) return(NULL)
  dw <- w / n
  children <- list()
  for (i in seq_len(n)) {
    dx <- x + (i - 1) * dw
    children[[i]] <- ksl_rect(dx, y, dw - 2, h, rx = 1,
                              fill = "#6c757d", stroke = "#30363d")
  }
  do.call(shiny::tags$g, children)
}

ksl_drive_g <- function(x, y, w, h, idx, temp = NA_real_) {
  fill <- if (is.finite(temp)) ksl_temp_color(temp) else "#6c757d"
  children <- list(
    ksl_rect(x, y, w, h, rx = 3, fill = fill, stroke = "#8b949e", stroke_width = 1),
    ksl_text(x + w / 2, y + h / 2, paste0("DRV", idx), size = "9px", weight = "bold")
  )
  do.call(shiny::tags$g, children)
}

ksl_service_g <- function(x, y, w, h, label, sub = "") {
  children <- list(
    ksl_rect(x, y, w, h, rx = 4, fill = "#21262d", stroke = "#8b949e", stroke_width = 1),
    ksl_text(x + w / 2, y + h / 2, label, size = "9px", weight = "bold"),
    if (nzchar(sub)) ksl_text(x + w / 2, y + h / 2 + 12, sub, size = "8px") else NULL
  )
  do.call(shiny::tags$g, children)
}

ksl_psu_g <- function(x, y, w, h, idx, power_w, current_a, voltage_v) {
  active <- is.finite(current_a) && current_a > 0.2
  fill <- if (active) "#3fb950" else "#6c757d"
  main <- if (is.finite(power_w)) paste0(round(power_w, 0), "W") else "PSU"
  sub <- if (is.finite(current_a) && is.finite(voltage_v))
           paste0(current_a, "A / ", voltage_v, "V") else ""
  children <- list(
    ksl_rect(x, y, w, h, rx = 4, fill = fill, stroke = "#8b949e", stroke_width = 1),
    ksl_text(x + w / 2, y + h / 2, main, size = "10px", weight = "bold"),
    if (nzchar(sub)) ksl_text(x + w / 2, y + h / 2 + 14, sub, size = "8px") else NULL,
    ksl_text(x + w / 2, y - 10, paste0("PSU", idx), size = "9px", weight = "bold")
  )
  do.call(shiny::tags$g, children)
}

# ---------------------------------------------------------------------------
# Layout builder
# ---------------------------------------------------------------------------

ksl_server_counts <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  m <- tolower(ksl_topology_or(hw$model, ""))

  gpus <- if (isTRUE(sl$gpu_total > 0)) as.integer(sl$gpu_total) else 0L
  if (isTRUE(gp$count > 0) && gpus == 0L) gpus <- as.integer(gp$count)

  fan_groups <- ksl_fan_groups(bmc$fans)
  n_fans <- if (!is.null(fan_groups)) length(fan_groups) else 6L

  psu_info <- ksl_psu_info(if (is.null(bmc$sdr)) "" else bmc$sdr$raw)
  n_psu <- length(psu_info)

  cpus <- 1L
  dimms <- 8L
  drives <- 4L

  if (grepl("r430|r440|r450|r550|r650|r660|r660xs|r6725", m)) {
    cpus <- if (grepl("r550|r650|r660|r760", m)) 2L else 1L
    dimms <- if (cpus == 2) 16L else 8L
    n_fans <- if (grepl("r450", m)) 7L else n_fans
  } else if (grepl("r730|r740|r740xd|r750|r760xs|r760xa|r7525", m)) {
    cpus <- 2L
    dimms <- if (grepl("r760", m)) 24L else 16L
    drives <- if (grepl("r740xd|r750|r760xs", m)) 8L else 4L
    n_fans <- if (grepl("r760", m)) 6L else 7L
  } else if (grepl("xe9680|dgx|esc4000|c4140", m)) {
    cpus <- 2L
    dimms <- 32L
    drives <- if (grepl("xe9680|dgx", m)) 4L else 8L
    if (gpus == 0L) gpus <- if (grepl("c4140", m)) 4L else 8L
  }

  if (!is.null(hw$cpu_sockets) && is.numeric(hw$cpu_sockets) && hw$cpu_sockets > 0)
    cpus <- as.integer(hw$cpu_sockets)

  list(u = ksl_u_height(hw$model), cpus = cpus, dimms = dimms, drives = drives,
       fans = n_fans, fan_groups = fan_groups, psus = n_psu, psu_info = psu_info,
       gpus = gpus)
}

ksl_build_layout <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  cts <- ksl_server_counts(node)

  W <- 1280
  H <- 560
  brand <- ksl_brand_color(hw$manufacturer, hw$model)
  man <- ksl_topology_or(hw$manufacturer, "")
  mod <- ksl_topology_or(hw$model, "model")
  model <- if (nzchar(man)) paste(man, mod) else mod

  children <- list()

  # Background
  children[[1]] <- ksl_rect(0, 0, W, H, rx = 8, fill = "#0d1117",
                            stroke = brand, stroke_width = 3, class = "ksl-topo-chassis")

  # Header
  pwr_total <- ksl_sdr_numeric(if (is.null(bmc$sdr)) "" else bmc$sdr$raw, "^Pwr Consumption\\s*\\|")
  if (!is.finite(pwr_total)) pwr_total <- ksl_topology_num(if (!is.null(bmc$power_w)) bmc$power_w$value else NULL, NA_real_)
  pwr_str <- if (is.finite(pwr_total)) paste0(pwr_total, " W") else ""
  sdr <- if (is.null(bmc$sdr)) "" else bmc$sdr$raw
  inlet <- ksl_sdr_numeric(sdr, "^Inlet Temp\\s*\\|")
  exhaust <- ksl_sdr_numeric(sdr, "^Exhaust Temp\\s*\\|")
  children <- c(children,
                list(ksl_text(40, 32, "REAR / I/O", size = "12px", fill = brand, anchor = "start", weight = "bold"),
                     if (is.finite(inlet)) ksl_text(40, 50,
                                                    paste0("INLET ", round(inlet, 0), "C"),
                                                    size = "9px", fill = "#8b949e", anchor = "start") else NULL,
                     ksl_text(W / 2, 32, model, size = "14px", fill = "#c9d1d9", weight = "bold"),
                     ksl_text(W - 40, 32, "INTERNAL TOPOLOGY", size = "12px", fill = brand, anchor = "end", weight = "bold"),
                     if (is.finite(exhaust)) ksl_text(W - 40, 50,
                                                      paste0("EXHAUST ", round(exhaust, 0), "C"),
                                                      size = "9px", fill = "#8b949e", anchor = "end") else NULL,
                     if (nzchar(pwr_str)) ksl_text(W - 40, 65, pwr_str, size = "11px", fill = "#8b949e", anchor = "end") else NULL))

  # Zones
  zone_y <- 70
  zone_h <- 420
  zones <- list(
    list(name = "STORAGE ZONE", x = 40, w = 200),
    list(name = "COOLING ZONE", x = 260, w = 240),
    list(name = "COMPUTE ZONE",  x = 520, w = 320),
    list(name = "SERVICE / I/O ZONE", x = 860, w = 180),
    list(name = "POWER ZONE",    x = 1060, w = 180)
  )
  for (z in zones) {
    children <- c(children, list(ksl_zone_box(z$name, z$x, zone_y, z$w, zone_h, brand)))
  }

  # Storage
  z <- zones[[1]]
  n <- cts$drives
  drive_cols <- if (n <= 4) 2 else if (n <= 6) 3 else 6
  drive_rows <- ceiling(n / drive_cols)
  drive_w <- min(70, (z$w - 60) / drive_cols - 10)
  drive_h <- min(50, (zone_h - 120) / drive_rows - 10)
  start_x <- z$x + (z$w - drive_cols * (drive_w + 10) + 10) / 2
  start_y <- zone_y + 60
  children <- c(children,
                list(ksl_text(z$x + z$w / 2, zone_y + 45,
                              if (n > 0) paste0("Up to ", n, " Drives") else "Storage",
                              size = "9px", fill = "#8b949e")))
  for (i in seq_len(n)) {
    r <- floor((i - 1) / drive_cols)
    c <- (i - 1) %% drive_cols
    dx <- start_x + c * (drive_w + 10)
    dy <- start_y + r * (drive_h + 10)
    children <- c(children, list(ksl_drive_g(dx, dy, drive_w, drive_h, i)))
  }

  # Cooling
  z <- zones[[2]]
  fan_groups <- cts$fan_groups
  if (is.null(fan_groups) || length(fan_groups) == 0) {
    fan_groups <- lapply(seq_len(max(1, cts$fans)), function(i) list(idx = i, a = NA_real_, b = NA_real_))
  }
  n <- length(fan_groups)
  fan_cols <- if (n <= 4) 1 else if (n <= 8) 2 else 3
  fan_rows <- ceiling(n / fan_cols)
  fan_d <- min(80, (z$w - 60) / fan_cols - 20,
               (zone_h - 120) / fan_rows - 20)
  start_x <- z$x + (z$w - fan_cols * (fan_d + 20) + 20) / 2
  start_y <- zone_y + 60
  for (i in seq_len(n)) {
    g <- fan_groups[[i]]
    r <- floor((i - 1) / fan_cols)
    c <- (i - 1) %% fan_cols
    dx <- start_x + c * (fan_d + 20)
    dy <- start_y + r * (fan_d + 20)
    children <- c(children, list(ksl_fan_g(dx, dy, fan_d, g$idx, g$a, g$b)))
  }

  # Compute
  z <- zones[[3]]
  n_cpu <- cts$cpus
  cpu_w <- 90
  cpu_h <- 120
  cpu_gap <- 20
  cpu_total <- n_cpu * cpu_w + (n_cpu - 1) * cpu_gap
  cpu_start_x <- z$x + (z$w - cpu_total) / 2
  cpu_y <- zone_y + 80
  cpu_temp <- ksl_topology_num(bmc$cpu_temp_max_c, NA_real_)
  if (!is.finite(cpu_temp)) cpu_temp <- ksl_topology_num(if (!is.null(bmc$temperatures)) bmc$temperatures[[1]]$value_c else NA, NA_real_)

  # DIMM banks on each side of the CPU block
  n_dimms <- cts$dimms
  dimms_per_bank <- ceiling(n_dimms / (n_cpu + 1))
  dimm_w <- 20
  dimm_h <- 14
  dimm_gap <- 3

  # Left bank
  left_x <- z$x + 25
  left_n <- min(dimms_per_bank, n_dimms)
  children <- c(children,
                list(ksl_dimms_g(left_x, cpu_y, left_n, dimm_w,
                                dimm_h * left_n + dimm_gap * (left_n - 1))))
  # Right bank
  right_n <- n_dimms - left_n
  if (right_n > 0) {
    right_x <- z$x + z$w - 25 - dimm_w
    children <- c(children,
                  list(ksl_dimms_g(right_x, cpu_y, right_n, dimm_w,
                                  dimm_h * right_n + dimm_gap * (right_n - 1))))
  }

  # CPUs
  for (i in seq_len(n_cpu)) {
    cx <- cpu_start_x + (i - 1) * (cpu_w + cpu_gap)
    children <- c(children, list(ksl_cpu_g(cx, cpu_y, cpu_w, cpu_h, i, cpu_temp)))
  }

  children <- c(children, list(ksl_text(z$x + z$w / 2, zone_y + 45, "CPU / MEMORY",
                                        size = "9px", fill = "#8b949e")))

  # Service / I/O
  z <- zones[[4]]
  svc_items <- list(
    list("PCIe Riser", ""),
    list("Power Mgmt", if (is.finite(pwr_total)) paste0(round(pwr_total, 0), "W") else ""),
    list("iDRAC / LOM", "")
  )
  svc_w <- 120
  svc_h <- 80
  svc_y <- zone_y + 60
  for (item in svc_items) {
    sx <- z$x + (z$w - svc_w) / 2
    children <- c(children,
                  list(ksl_service_g(sx, svc_y, svc_w, svc_h, item[[1]], item[[2]])))
    svc_y <- svc_y + svc_h + 30
  }

  # Power
  z <- zones[[5]]
  n_psu <- max(1, cts$psus)
  psu_w <- 70
  psu_h <- 140
  psu_gap <- 20
  psu_total <- n_psu * psu_w + (n_psu - 1) * psu_gap
  psu_start_x <- z$x + (z$w - psu_total) / 2
  psu_y <- zone_y + 80
  for (i in seq_len(n_psu)) {
    p <- if (length(cts$psu_info) >= i) cts$psu_info[[i]] else list(current_a = NA, voltage_v = NA, power_w = NA)
    children <- c(children,
                  list(ksl_psu_g(psu_start_x + (i - 1) * (psu_w + psu_gap),
                                 psu_y, psu_w, psu_h, i,
                                 p$power_w, p$current_a, p$voltage_v)))
  }

  # Footer
  children <- c(children,
                list(ksl_text(40, H - 20,
                              "CLEAN LINE TOPOLOGY - MANUAL-GROUNDED COMPONENT MAP",
                              size = "9px", fill = "#8b949e", anchor = "start"),
                     ksl_text(W - 40, H - 20,
                              "COMPONENT-LEVEL SENSORS MAP",
                              size = "9px", fill = "#8b949e", anchor = "end")))

  # Legend
  leg <- list(list("#3fb950", "healthy"), list("#f0883e", "warning"),
              list("#f85149", "critical"), list("#6c757d", "missing"))
  lx <- 40
  for (l in leg) {
    children <- c(children,
                  list(ksl_rect(lx, H - 55, 10, 10, rx = 2, fill = l[[1]], stroke = l[[1]]),
                       ksl_text(lx + 14, H - 50, l[[2]], size = "9px", fill = "#8b949e", anchor = "start")))
    lx <- lx + 70
  }

  list(W = W, H = H, brand = brand, model = model, children = children,
       power_total = pwr_total)
}

ksl_server_svg <- function(layout) {
  do.call(shiny::tags$svg,
          c(list(viewBox = paste("0 0", layout$W, layout$H),
                 width = "100%", height = "auto",
                 preserveAspectRatio = "xMidYMid meet",
                 xmlns = "http://www.w3.org/2000/svg",
                 style = paste0("max-height:", layout$H, "px;")),
            layout$children))
}

#' Topology tab for the node drawer
ksl_tab_topology <- function(node) {
  if (is.null(node) || is.null(node$hardware)) {
    return(shiny::div(class = "ksl-empty",
                      shiny::strong("No hardware data for topology.")))
  }
  layout <- ksl_build_layout(node)
  pwr <- if (is.finite(layout$power_total)) paste0(layout$power_total, " W") else ""
  shiny::div(class = "ksl-topology-panel",
             ksl_server_svg(layout))
}
