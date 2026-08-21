# =============================================================================
# topology.R — brand-aware, zone-based physical server diagram
#
# Draws each server from live SDR/collection data.  Fans, PSUs, power and
# temperature are read from the cache.  Components are placed in a spacious
# top-down rack view so nothing overlaps and no connector lines cross.
# =============================================================================

ksl_topology_or <- function(x, y = "") {
  if (is.null(x) || length(x) == 0) return(y)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (length(x) == 0 || is.na(x[1])) return(y)
  as.character(x[1])
}

ksl_topology_num <- function(x, default = 0) {
  if (is.null(x)) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  v <- suppressWarnings(as.numeric(x[1]))
  if (length(v) == 0 || is.na(v)) default else v
}

ksl_brand_color <- function(manufacturer) {
  man <- tolower(ksl_topology_or(manufacturer, ""))
  if (grepl("dell", man))        return("#007DB8")
  if (grepl("supermicro", man))  return("#00A651")
  if (grepl("nvidia", man))      return("#76B900")
  if (grepl("asustek|asus", man)) return("#00539B")
  "#6c757d"
}

ksl_u_height <- function(model) {
  m <- tolower(gsub("\\s+", "", model, perl = TRUE))
  if (grepl("r430|r440|r450|r550|r630|r650|r660|r660xs|r6725|c4140", m)) return(1L)
  if (grepl("r730|r740|r760|r760xs|r760xa|r750|r7525|r740xd", m)) return(2L)
  if (grepl("xe9680|esc4000|dgxa100|dgx", m)) return(4L)
  if (grepl("ssg-540p|ssg-640p|ssg-2029p", m)) return(4L)
  1L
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

ksl_sdr_count_pattern <- function(raw, pattern) {
  if (is.null(raw) || !nzchar(as.character(raw[1]))) return(0L)
  text <- as.character(raw[1])
  lines <- strsplit(text, "\n", fixed = TRUE)[[1]]
  as.integer(sum(grepl(pattern, lines, perl = TRUE)))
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

ksl_temp_color <- function(c, type = "") {
  if (!is.finite(c)) return("#6c757d")
  lim <- switch(type,
                cpu  = c(75, 90),
                gpu  = c(70, 85),
                dimm = c(70, 85),
                psu  = c(55, 70),
                drive = c(55, 70),
                c(65, 80))
  if (c >= lim[2]) "#f85149" else if (c >= lim[1]) "#f0883e" else "#3fb950"
}

ksl_fan_color <- function(rpm) {
  if (!is.finite(rpm)) return("#6c757d")
  if (rpm >= 14000) "#f85149" else if (rpm >= 10000) "#f0883e" else "#58a6ff"
}

ksl_psu_color <- function(psu, brand) {
  if (is.finite(psu$current_a) && psu$current_a > 0.2) "#3fb950" else "#6c757d"
}

# ---------------------------------------------------------------------------
# Layout builder (data-driven from SDR)
# ---------------------------------------------------------------------------

ksl_server_counts <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  sdr_raw <- if (is.null(bmc$sdr)) "" else bmc$sdr$raw
  m <- tolower(ksl_topology_or(hw$model, ""))

  gpus <- if (isTRUE(sl$gpu_total > 0)) as.integer(sl$gpu_total) else 0L
  if (isTRUE(gp$count > 0) && gpus == 0L) gpus <- as.integer(gp$count)

  # Live fan groups
  fan_groups <- ksl_fan_groups(bmc$fans)
  n_fans <- if (!is.null(fan_groups)) length(fan_groups) else 0L

  # Live PSUs from SDR
  psu_info <- ksl_psu_info(sdr_raw)
  n_psu <- length(psu_info)

  # Defaults from model if SDR does not cover it
  cpus <- 1L; dimms <- 8L; drives <- 4L; psus <- 2L
  if (n_psu == 0) n_psu <- 2L
  if (n_fans == 0) n_fans <- 6L

  if (grepl("r430|r440|r450|r550|r650|r660|r660xs|r6725", m)) {
    cpus <- if (grepl("r550|r650|r660|r760", m)) 2L else 1L
    dimms <- if (cpus == 2) 16L else 8L
    drives <- 4L
    if (n_fans == 6L) n_fans <- if (grepl("r450", m)) 7L else 6L
  } else if (grepl("r730|r740|r740xd|r750|r760xs|r760xa|r7525", m)) {
    cpus <- 2L
    dimms <- if (grepl("r760", m)) 24L else 16L
    drives <- if (grepl("r740xd|r750|r760xs", m)) 8L else 4L
    if (n_fans == 6L) n_fans <- if (grepl("r760", m)) 6L else 7L
  } else if (grepl("xe9680|dgx|esc4000|c4140", m)) {
    cpus <- 2L
    dimms <- 32L
    if (n_fans == 6L) n_fans <- 7L
    psus <- if (grepl("xe9680|dgxa100", m)) 6L else 4L
    drives <- if (grepl("xe9680|dgx", m)) 4L else 8L
    if (gpus == 0L) gpus <- if (grepl("c4140", m)) 4L else 8L
  } else if (grepl("ssg-540p|ssg-640p|ssg-2029p", m)) {
    cpus <- 1L; dimms <- 8L; drives <- 36L; gpus <- 0L
    if (n_fans == 6L) n_fans <- 7L
  }

  if (!is.null(hw$cpu_sockets) && is.numeric(hw$cpu_sockets) && hw$cpu_sockets > 0)
    cpus <- as.integer(hw$cpu_sockets)

  list(u = ksl_u_height(hw$model), cpus = cpus, dimms = dimms, drives = drives,
       fans = n_fans, fan_groups = fan_groups, psus = n_psu, psu_info = psu_info,
       gpus = gpus)
}

ksl_map_temp <- function(temps, rx) {
  if (is.null(temps) || length(temps) == 0) return(NA_real_)
  for (t in temps) {
    nm <- tolower(ksl_topology_or(if (!is.null(t$name)) t$name else t$sensor, ""))
    if (grepl(rx, nm, perl = TRUE)) {
      v <- suppressWarnings(as.numeric(ksl_topology_or(t$value_c, NA)))
      if (length(v) && is.finite(v)) return(v)
    }
  }
  NA_real_
}

ksl_add_component <- function(comps, shape, x, y, w, h, label,
                              value = "", sublabel = "", fill = NULL, class = "") {
  c(comps, list(list(shape = shape, x = x, y = y, w = w, h = h,
                     label = label, value = value, sublabel = sublabel,
                     fill = fill, class = class)))
}

ksl_build_layout <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  cts <- ksl_server_counts(node)

  u <- cts$u
  W <- 900
  n_comp <- cts$drives + cts$fans + cts$cpus + cts$dimms + cts$gpus + cts$psus
  H <- max(u * 220, 360, n_comp * 22 + 80)
  M <- 14
  comps <- list()
  brand <- ksl_brand_color(hw$manufacturer)

  # Airflow/environment at the top
  inlet <- ksl_topology_num(bmc$inlet_temp_c, NA_real_)
  exhaust <- ksl_map_temp(bmc$temperatures, "exhaust")
  comps <- ksl_add_component(comps, "rect", M, 8, 80, 24,
                             "INLET", if (is.finite(inlet)) paste0(round(inlet, 0), "C") else "",
                             fill = ksl_temp_color(inlet, "cpu"), class = "ksl-topo-env")
  if (is.finite(exhaust)) {
    comps <- ksl_add_component(comps, "rect", W - M - 80, 8, 80, 24,
                               "EXH", paste0(round(exhaust, 0), "C"),
                               fill = ksl_temp_color(exhaust, "cpu"), class = "ksl-topo-env")
  }

  # Zone 1: front drives
  n <- cts$drives
  if (n > 0 && n <= 80) {
    y <- 44
    cols <- if (n <= 4) n else if (n <= 8) 4 else 6
    rows <- ceiling(n / cols)
    zh <- max(80, H * 0.18)
    dw <- max(26, (W - 2 * M) / cols - 10)
    dh <- max(26, (zh - 20) / rows - 10)
    for (i in seq_len(n)) {
      r <- floor((i - 1) / cols)
      c <- (i - 1) %% cols
      cx <- M + c * (dw + 10) + 5
      cy <- y + r * (dh + 10) + 5
      v <- ksl_map_temp(bmc$temperatures, paste0("(?:nvme|ssd|hdd|drive).*", i))
      comps <- ksl_add_component(comps, "rect", cx, cy, dw, dh,
                                 paste0("DRV", i),
                                 if (is.finite(v)) paste0(round(v, 0), "C") else "",
                                 fill = ksl_temp_color(v, "drive"), class = "ksl-topo-drive")
    }
  }

  # Zone 2: fan wall
  fan_groups <- cts$fan_groups
  if (is.null(fan_groups) || length(fan_groups) == 0) {
    fan_groups <- lapply(seq_len(max(1, cts$fans)), function(i) list(idx = i, a = NA_real_, b = NA_real_))
  }
  n <- length(fan_groups)
  if (n > 0 && n <= 24) {
    y_fan <- 130
    zh <- if (n <= 8) 110 else 190
    fan_w <- min(90, (W - 2 * M) / min(n, 8) - 14)
    fan_h <- 80
    fan_cols <- min(n, 8)
    fan_rows <- ceiling(n / fan_cols)
    for (i in seq_len(n)) {
      g <- fan_groups[[i]]
      r <- floor((i - 1) / fan_cols)
      c <- (i - 1) %% fan_cols
      cx <- M + c * (fan_w + 14) + 7
      cy <- y_fan + r * (fan_h + 24) + 12
      rpm_a <- g$a
      rpm_b <- g$b
      val <- if (is.finite(rpm_a)) paste0("A:", rpm_a) else ""
      sub <- if (is.finite(rpm_b)) paste0("B:", rpm_b) else ""
      rpm_val <- if (is.finite(rpm_a)) rpm_a else if (is.finite(rpm_b)) rpm_b else NA_real_
      comps <- ksl_add_component(comps, "circle", cx, cy, fan_w, fan_h,
                                 paste0("FAN", g$idx), val, sub,
                                 fill = ksl_fan_color(rpm_val), class = "ksl-topo-fan")
    }
  }

  # Zone 3: compute
  yc <- max(220, if (n > 8) y_fan + 170 else y_fan + 110)
  ch <- max(140, H * 0.35)
  # CPUs
  n <- cts$cpus
  if (n > 0 && n <= 4) {
    cw <- min(90, (W - 2 * M) / n - 30)
    ch_s <- min(cw, ch * 0.45)
    cpu_temps <- bmc$temperatures
    cpu_max <- ksl_topology_num(bmc$cpu_temp_max_c, NA_real_)
    for (i in seq_len(n)) {
      cx <- M + (i - 0.5) * (W - 2 * M) / n - cw / 2
      v <- if (is.finite(cpu_max)) cpu_max else ksl_map_temp(cpu_temps, paste0("cpu.*", i, "|processor.*", i, "|cpu temp"))
      if (!is.finite(v)) v <- ksl_map_temp(cpu_temps, "temp")
      comps <- ksl_add_component(comps, "rect", cx, yc + 8, cw, ch_s,
                                 paste0("CPU", i),
                                 if (is.finite(v)) paste0(round(v, 0), "C") else "",
                                 fill = ksl_temp_color(v, "cpu"), class = "ksl-topo-cpu")
    }
  }

  # DIMMs
  n <- cts$dimms
  if (n > 0 && n <= 48) {
    cols <- if (n <= 8) n else if (n <= 16) 8 else 12
    rows <- ceiling(n / cols)
    dimm_w <- 22
    dimm_h <- 44
    start_y <- yc + ch * 0.52
    for (i in seq_len(n)) {
      r <- floor((i - 1) / cols)
      c <- (i - 1) %% cols
      row_cols <- if (r < rows - 1) cols else n - (r * cols)
      row_width <- row_cols * dimm_w + (row_cols - 1) * 4
      start_x <- (W - row_width) / 2
      cx <- start_x + c * (dimm_w + 4)
      cy <- start_y + r * (dimm_h + 8)
      v <- ksl_map_temp(bmc$temperatures, paste0("dimm.*", i, "|mem.*", i))
      comps <- ksl_add_component(comps, "rect", cx, cy, dimm_w, dimm_h,
                                 paste0("D", i),
                                 if (is.finite(v)) paste0(round(v, 0), "C") else "",
                                 fill = ksl_temp_color(v, "dimm"), class = "ksl-topo-dimm")
    }
  }

  # GPUs
  n <- cts$gpus
  if (n > 0 && n <= 16) {
    gp <- if (is.null(node$gpu)) list() else node$gpu
    gpu_cols <- if (n <= 4) n else if (n <= 8) 4 else 4
    gpu_rows <- ceiling(n / gpu_cols)
    gw <- (W - 2 * M) / gpu_cols - 14
    gh <- min(70, (H * 0.25) / gpu_rows - 8)
    gy <- yc + ch + 20
    for (i in seq_len(n)) {
      r <- floor((i - 1) / gpu_cols)
      c <- (i - 1) %% gpu_cols
      cx <- M + c * (gw + 14)
      cy <- gy + r * (gh + 10)
      d <- if (!is.null(gp$devices) && length(gp$devices) >= i) gp$devices[[i]] else NULL
      t <- ksl_topology_num(d$temperature_c, NA_real_)
      u <- ksl_topology_num(d$utilization_pct, NA_real_)
      v <- if (is.finite(t)) paste0(round(t, 0), "C") else ""
      sub <- if (is.finite(u)) paste0(round(u, 0), "%") else ""
      comps <- ksl_add_component(comps, "rect", cx, cy, gw, gh,
                                 paste0("GPU", i - 1), v, sub,
                                 fill = ksl_temp_color(t, "gpu"), class = "ksl-topo-gpu")
    }
  }

  # Zone 4: power
  psu_info <- cts$psu_info
  n <- max(1, cts$psus)
  if (n > 0 && n <= 6) {
    pw <- min(100, (W - 2 * M) / n - 24)
    ph <- 50
    py <- H - ph - 18
    for (i in seq_len(n)) {
      cx <- M + (i - 0.5) * (W - 2 * M) / n - pw / 2
      p <- if (length(psu_info) >= i) psu_info[[i]] else list(current_a = NA, voltage_v = NA, power_w = NA)
      v <- if (is.finite(p$power_w)) paste0(round(p$power_w, 0), "W") else ""
      sub <- paste0(if (is.finite(p$current_a)) paste0(p$current_a, "A") else "",
                    if (is.finite(p$current_a) && is.finite(p$voltage_v)) " / " else "",
                    if (is.finite(p$voltage_v)) paste0(p$voltage_v, "V") else "")
      comps <- ksl_add_component(comps, "rect", cx, py, pw, ph,
                                 paste0("PSU", i), v, sub,
                                 fill = ksl_psu_color(p, brand), class = "ksl-topo-psu")
    }
  }

  # Total power label
  pwr_total <- ksl_sdr_numeric(bmc$sdr$raw, "^Pwr Consumption\\s*\\|")
  if (!is.finite(pwr_total)) pwr_total <- ksl_topology_num(if (!is.null(bmc$power_w)) bmc$power_w$value else NULL, NA_real_)

  list(u = u, W = W, H = H, brand = brand,
       model = paste(ksl_topology_or(hw$manufacturer, "Unknown"),
                     ksl_topology_or(hw$model, "model")),
       power_total = pwr_total,
       components = comps)
}

# ---------------------------------------------------------------------------
# SVG rendering
# ---------------------------------------------------------------------------

ksl_render_component <- function(c) {
  if (c$shape == "circle") {
    cx <- c$x + c$w / 2
    cy <- c$y + c$h / 2
    r <- min(c$w, c$h) / 2 - 2
    shiny::tag("circle", list(cx = round(cx, 1), cy = round(cy, 1),
                              r = round(max(4, r), 1), fill = c$fill,
                              stroke = "#21262d", "stroke-width" = 1.5,
                              class = c$class))
  } else {
    shiny::tag("rect", list(x = round(c$x, 1), y = round(c$y, 1),
                            width = round(c$w, 1), height = round(c$h, 1),
                            rx = 4, fill = c$fill, stroke = "#21262d",
                            "stroke-width" = 1.2, class = c$class))
  }
}

ksl_render_label <- function(c) {
  tx <- c$x + c$w / 2
  ty <- c$y + c$h / 2
  has_sub <- nzchar(c$sublabel)
  label_y <- if (has_sub) ty - 6 else ty - 2
  value_y <- if (has_sub) ty + 7 else ty + 10
  sub_y <- if (has_sub) ty + 17 else ty

  children <- list(
    shiny::tag("text", list(x = round(tx, 1), y = round(label_y, 1),
                            fill = "#0d1117", "font-size" = "9px",
                            "font-weight" = "bold",
                            "text-anchor" = "middle", "dominant-baseline" = "middle",
                            "font-family" = "sans-serif", c$label)),
    shiny::tag("text", list(x = round(tx, 1), y = round(value_y, 1),
                            fill = "#0d1117", "font-size" = "8px",
                            "text-anchor" = "middle", "dominant-baseline" = "middle",
                            "font-family" = "monospace",
                            if (nzchar(c$value)) c$value else " "))
  )
  if (has_sub) {
    children[[3]] <- shiny::tag("text", list(x = round(tx, 1), y = round(sub_y, 1),
                                             fill = "#0d1117", "font-size" = "7px",
                                             "text-anchor" = "middle", "dominant-baseline" = "middle",
                                             "font-family" = "monospace", c$sublabel))
  }
  do.call(shiny::tagList, children)
}

ksl_server_svg <- function(layout) {
  children <- list(
    shiny::tag("rect", list(x = 0, y = 0, width = layout$W, height = layout$H,
                            rx = 8, fill = "#0d1117",
                            stroke = layout$brand, "stroke-width" = 5,
                            class = "ksl-topo-chassis")),
    # Airflow arrows along the centre (straight, non-crossing)
    shiny::tag("line", list(x1 = 120, y1 = 25, x2 = 120, y2 = layout$H - 25,
                            stroke = layout$brand, "stroke-width" = 1,
                            "stroke-dasharray" = "4,4", opacity = 0.25)),
    shiny::tag("text", list(x = 115, y = 22, fill = layout$brand,
                            "font-size" = "10px", "font-weight" = "bold",
                            "font-family" = "sans-serif", "IN")),
    shiny::tag("text", list(x = layout$W - 130, y = 22, fill = layout$brand,
                            "font-size" = "10px", "font-weight" = "bold",
                            "font-family" = "sans-serif", "OUT")),
    shiny::tag("line", list(x1 = 120, y1 = layout$H - 35, x2 = 120,
                            y2 = layout$H - 25, stroke = layout$brand,
                            "stroke-width" = 1.5, "marker-end" = "url(#arrow)")),
    shiny::tag("defs", list(
      shiny::tag("marker", list(id = "arrow", markerWidth = 6, markerHeight = 6,
                                refX = 5, refY = 3, orient = "auto",
                                shiny::tag("path", list(d = "M0,0 L6,3 L0,6 Z",
                                                        fill = layout$brand))))
    ))
  )

  for (c in layout$components) {
    children <- c(children, list(ksl_render_component(c), ksl_render_label(c)))
  }

  shiny::tag("svg", list(viewBox = paste("0 0", layout$W, layout$H),
                         width = "100%", height = "auto",
                         preserveAspectRatio = "xMidYMid meet",
                         xmlns = "http://www.w3.org/2000/svg",
                         style = paste0("max-height:", layout$H, "px;"),
                         do.call(shiny::tagList, children)))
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
             shiny::div(class = "ksl-topology-title",
                        shiny::span(class = "ksl-topology-model", layout$model),
                        shiny::span(class = "ksl-topology-u", paste0(layout$u, "U")),
                        if (nzchar(pwr)) shiny::span(class = "ksl-topology-power", pwr) else NULL),
             ksl_server_svg(layout),
             shiny::div(class = "ksl-topology-legend",
                        "Green = normal · Orange = warm · Red = hot · Blue = fan · Gray = no sensor"))
}
