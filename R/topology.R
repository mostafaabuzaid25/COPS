# =============================================================================
# topology.R — brand-aware, zone-based physical server diagram
#
# No external bundle or package.  Uses only shiny / jsonlite.
# Top-down rack-internal view: front (drives), cooling (fans), compute (CPU,
# DIMM, GPU), service, and power (PSU).  Components are grid-packed so nothing
# overlaps and no connector lines cross (no connector lines are drawn).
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
  v <- suppressWarnings(as.integer(x[1]))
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

ksl_server_counts <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  m <- tolower(ksl_topology_or(hw$model, ""))

  gpus <- if (isTRUE(sl$gpu_total > 0)) as.integer(sl$gpu_total) else 0L
  if (isTRUE(gp$count > 0) && gpus == 0L) gpus <- as.integer(gp$count)

  cpus <- 1L
  dimms <- 8L
  drives <- 4L
  fans <- 6L
  psus <- 2L

  if (grepl("r430|r440|r450|r550|r650|r660|r660xs|r6725", m)) {
    cpus <- if (grepl("r550|r650|r660|r760", m)) 2L else 1L
    dimms <- if (cpus == 2) 16L else 8L
    fans <- 6L
  } else if (grepl("r730|r740|r740xd|r750|r760xs|r760xa|r7525", m)) {
    cpus <- 2L
    dimms <- if (grepl("r760", m)) 24L else 16L
    drives <- if (grepl("r740xd|r750|r760xs", m)) 8L else 4L
    fans <- if (grepl("r760", m)) 6L else 7L
  } else if (grepl("xe9680|dgx|esc4000|c4140", m)) {
    cpus <- 2L
    dimms <- 32L
    fans <- 7L
    psus <- if (grepl("xe9680|dgxa100", m)) 6L else 4L
    drives <- if (grepl("xe9680|dgx", m)) 4L else 8L
    if (gpus == 0L) gpus <- if (grepl("c4140", m)) 4L else 8L
  } else if (grepl("ssg-540p|ssg-640p|ssg-2029p", m)) {
    cpus <- 1L
    dimms <- 8L
    fans <- 7L
    drives <- 36L
    gpus <- 0L
    psus <- 2L
  }

  # Overrule with live data where available
  if (!is.null(hw$cpu_sockets) && is.numeric(hw$cpu_sockets) && hw$cpu_sockets > 0)
    cpus <- as.integer(hw$cpu_sockets)

  list(u = ksl_u_height(hw$model), cpus = cpus, dimms = dimms, drives = drives,
       fans = fans, psus = psus, gpus = gpus)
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

ksl_map_fan <- function(fans, idx) {
  if (is.null(fans) || length(fans) < idx) return(NA_real_)
  fan <- fans[[idx]]
  if (is.null(fan)) return(NA_real_)
  v <- suppressWarnings(as.numeric(ksl_topology_or(fan$rpm, NA)))
  if (length(v) && is.finite(v)) return(v) else NA_real_
}

ksl_map_gpu <- function(devices, idx, field) {
  if (is.null(devices) || length(devices) < idx) return(NA_real_)
  d <- devices[[idx]]
  v <- suppressWarnings(as.numeric(ksl_topology_or(d[[field]], NA)))
  if (length(v) && is.finite(v)) return(v) else NA_real_
}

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

ksl_add_component <- function(comps, shape, x, y, w, h, label, value = NA_real_, fill = NULL, class = "") {
  c(comps, list(list(shape = shape, x = x, y = y, w = w, h = h,
                     label = label, value = value, fill = fill, class = class)))
}

ksl_build_layout <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  cts <- ksl_server_counts(node)

  u <- cts$u
  W <- 800
  H <- u * 160
  M <- 12
  comps <- list()

  # Zone 1: front drives
  n <- cts$drives
  if (n > 0 && n <= 80) {
    cols <- min(n, 6)
    rows <- ceiling(n / cols)
    zh <- max(40, H * 0.15)
    dw <- max(20, (W - 2 * M) / cols - 6)
    dh <- max(20, (zh - 10) / rows - 6)
    for (i in seq_len(n)) {
      r <- floor((i - 1) / cols)
      c <- (i - 1) %% cols
      cx <- M + c * (dw + 6) + 3
      cy <- 10 + r * (dh + 6) + 3
      v <- ksl_map_temp(bmc$temperatures, paste0("(?:nvme|ssd|hdd|drive).*", i))
      comps <- ksl_add_component(comps, "rect", cx, cy, dw, dh,
                                 paste0("DRV", i), v,
                                 ksl_temp_color(v, "drive"), "ksl-topo-drive")
    }
  }

  # Zone 2: fans
  n <- cts$fans
  if (n > 0 && n <= 16) {
    cy <- H * 0.22
    r <- min(14, (W - 2 * M) / (n * 2.5))
    for (i in seq_len(n)) {
      cx <- M + (i - 0.5) * (W - 2 * M) / n
      v <- ksl_map_fan(bmc$fans, i)
      comps <- ksl_add_component(comps, "circle", cx - r, cy - r, 2 * r, 2 * r,
                                 paste0("FAN", i), v, "#58a6ff", "ksl-topo-fan")
    }
  }

  # Zone 3: compute
  yc <- H * 0.38
  ch <- H * 0.42
  # CPUs
  n <- cts$cpus
  if (n > 0 && n <= 4) {
    cw <- min(70, (W - 2 * M) / n - 20)
    ch_s <- min(cw, ch * 0.45)
    for (i in seq_len(n)) {
      cx <- M + (i - 0.5) * (W - 2 * M) / n - cw / 2
      v <- ksl_map_temp(bmc$temperatures, paste0("cpu", i, "|processor.*", i, "|cpu temp"))
      if (!is.finite(v)) v <- ksl_map_temp(bmc$temperatures, "cpu")
      comps <- ksl_add_component(comps, "rect", cx, yc + 5, cw, ch_s,
                                 paste0("CPU", i), v,
                                 ksl_temp_color(v, "cpu"), "ksl-topo-cpu")
    }
  }

  # DIMMs
  n <- cts$dimms
  if (n > 0 && n <= 48) {
    cols <- if (n <= 8) n else if (n <= 16) 8 else 12
    rows <- ceiling(n / cols)
    dimm_w <- 10
    dimm_h <- min(30, (ch * 0.45) / rows - 2)
    start_x <- M
    start_y <- yc + ch * 0.55
    for (i in seq_len(n)) {
      r <- floor((i - 1) / cols)
      c <- (i - 1) %% cols
      cx <- start_x + c * (dimm_w + 3)
      cy <- start_y + r * (dimm_h + 3)
      v <- ksl_map_temp(bmc$temperatures, paste0("dimm.*", i, "|mem.*", i))
      if (!is.finite(v)) v <- ksl_map_temp(bmc$temperatures, "dimm|memory")
      comps <- ksl_add_component(comps, "rect", cx, cy, dimm_w, dimm_h,
                                 paste0("DIMM", i), v,
                                 ksl_temp_color(v, "dimm"), "ksl-topo-dimm")
    }
  }

  # GPUs
  n <- cts$gpus
  if (n > 0 && n <= 16) {
    gpu_cols <- if (n <= 4) n else if (n <= 8) 4 else 4
    gpu_rows <- ceiling(n / gpu_cols)
    gw <- (W - 2 * M) / gpu_cols - 8
    gh <- min(50, (H * 0.2) / gpu_rows - 4)
    gy <- H * 0.65
    for (i in seq_len(n)) {
      r <- floor((i - 1) / gpu_cols)
      c <- (i - 1) %% gpu_cols
      cx <- M + c * (gw + 8)
      cy <- gy + r * (gh + 4)
      v <- ksl_map_gpu(gp$devices, i, "temperature_c")
      util <- ksl_map_gpu(gp$devices, i, "utilization_pct")
      comps <- ksl_add_component(comps, "rect", cx, cy, gw, gh,
                                 paste0("GPU", i - 1), v,
                                 ksl_temp_color(v, "gpu"), "ksl-topo-gpu")
    }
  }

  # Zone 4: power
  n <- cts$psus
  if (n > 0 && n <= 6) {
    pw <- min(90, (W - 2 * M) / n - 20)
    ph <- 30
    py <- H - ph - 10
    for (i in seq_len(n)) {
      cx <- M + (i - 0.5) * (W - 2 * M) / n - pw / 2
      v <- ksl_map_temp(bmc$temperatures, paste0("psu", i, "|power.*", i))
      comps <- ksl_add_component(comps, "rect", cx, py, pw, ph,
                                 paste0("PSU", i), v,
                                 ksl_temp_color(v, "psu"), "ksl-topo-psu")
    }
  }

  list(u = u, W = W, H = H, brand = ksl_brand_color(hw$manufacturer),
       model = paste(ksl_topology_or(hw$manufacturer, "Unknown"),
                     ksl_topology_or(hw$model, "model")),
       components = comps)
}

ksl_render_component <- function(c) {
  if (c$shape == "circle") {
    cx <- c$x + c$w / 2
    cy <- c$y + c$h / 2
    r <- c$w / 2
    shiny::tag("circle", list(cx = round(cx, 1), cy = round(cy, 1),
                              r = round(r, 1), fill = c$fill,
                              stroke = c$fill, "stroke-width" = 2,
                              class = c$class))
  } else {
    shiny::tag("rect", list(x = round(c$x, 1), y = round(c$y, 1),
                            width = round(c$w, 1), height = round(c$h, 1),
                            rx = 3, fill = c$fill, stroke = "#21262d",
                            "stroke-width" = 1, class = c$class))
  }
}

ksl_render_label <- function(c) {
  tx <- c$x + c$w / 2
  ty <- c$y + c$h / 2
  label <- c$label
  if (is.finite(c$value)) {
    label <- paste0(c$label, "\n", round(c$value, 0))
  }
  # Background to keep text readable
  shiny::tagList(
    shiny::tag("rect", list(x = round(c$x + 1, 1), y = round(c$y + 1, 1),
                            width = round(max(1, c$w - 2), 1),
                            height = 14, rx = 2, fill = "#0d1117", opacity = 0.7)),
    shiny::tag("text", list(x = round(tx, 1), y = round(ty, 1),
                            fill = "#c9d1d9", "font-size" = "9px",
                            "text-anchor" = "middle", "dominant-baseline" = "middle",
                            "font-family" = "monospace",
                            paste0(c$label, if (is.finite(c$value)) paste0(" ", round(c$value, 0)) else "")))
  )
}

ksl_server_svg <- function(layout) {
  children <- list(
    shiny::tag("rect", list(x = 0, y = 0, width = layout$W, height = layout$H,
                            rx = 6, fill = "#161b22",
                            stroke = layout$brand, "stroke-width" = 4,
                            class = "ksl-topo-chassis")),
    # zone labels
    shiny::tag("text", list(x = layout$W / 2, y = 12, fill = layout$brand,
                            "font-size" = "11px", "font-weight" = "bold",
                            "text-anchor" = "middle",
                            "font-family" = "sans-serif",
                            "FRONT  ->  COOLING  ->  COMPUTE  ->  POWER/REAR"))
  )

  for (c in layout$components) {
    children <- c(children, list(ksl_render_component(c), ksl_render_label(c)))
  }

  shiny::tag("svg", list(viewBox = paste("0 0", layout$W, layout$H),
                         width = "100%", height = "auto",
                         preserveAspectRatio = "xMidYMid meet",
                         xmlns = "http://www.w3.org/2000/svg",
                         style = paste0("max-height:", layout$u * 160, "px;"),
                         do.call(shiny::tagList, children)))
}

#' Topology tab for the node drawer (replaces the old GPU tab)
ksl_tab_topology <- function(node) {
  if (is.null(node) || is.null(node$hardware)) {
    return(shiny::div(class = "ksl-empty",
                      shiny::strong("No hardware data for topology.")))
  }
  layout <- ksl_build_layout(node)
  u_label <- paste0(layout$u, "U")
  shiny::div(class = "ksl-topology-panel",
             shiny::div(class = "ksl-topology-title",
                        shiny::span(class = "ksl-topology-model", layout$model),
                        shiny::span(class = "ksl-topology-u", u_label)),
             ksl_server_svg(layout),
             shiny::div(class = "ksl-topology-legend",
                        "Green = normal  ·  Orange = warm  ·  Red = hot  ·  Gray = no sensor"))
}
