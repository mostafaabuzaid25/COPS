# =============================================================================
# racks_workspace_ui.R — physical operations workspace around the rack renderer
# =============================================================================

cops_rack_filtered_names <- function(data, search = "") {
  if (is.null(data) || is.null(data$racks) || !length(data$racks)) return(character(0))
  racks <- names(data$racks)
  query <- tolower(trimws(cops_or_dash(search, "")))
  if (!nzchar(query)) return(racks)
  rack_match <- grepl(query, tolower(racks), fixed = TRUE)
  node_match <- vapply(racks, function(rack_name) {
    slots <- data$racks[[rack_name]]$slots %||% list()
    devices <- vapply(slots, function(slot) tolower(cops_or_dash(slot$device, "")), "")
    any(grepl(query, devices, fixed = TRUE))
  }, logical(1))
  racks[rack_match | node_match]
}

cops_rack_workspace_summary <- function(data) {
  empty <- list(
    racks = 0L, assets = 0L, servers = 0L, used_ru = 0L, free_ru = 0L,
    total_ru = 0L, capacity_percent = NA_real_, not_placed = 0L,
    power_w = 0, power_reporting = 0L, power_expected = 0L,
    power_coverage = NA_real_, powered_on = 0L, powered_off = 0L, offline = 0L,
    active_placements = 0L, pdu_bays = 0L, pdu_configured = 0L, pdu_rated = 0L
  )
  if (is.null(data) || is.null(data$racks) || !length(data$racks)) return(empty)

  racks <- data$racks
  assets <- 0L
  servers <- 0L
  total_ru <- 0L
  free_ru <- 0L
  power_w <- 0
  power_reporting <- 0L
  power_expected <- 0L
  live_nodes <- list()
  seen_nodes <- character(0)
  pdu_bays <- 0L
  pdu_configured <- 0L
  pdu_rated <- 0L

  for (rack in racks) {
    total_ru <- total_ru + as.integer(cops_safe_num(rack$height, 0))
    free_ru <- free_ru + as.integer(cops_safe_num(rack$free_units, 0))
    rack_power <- cops_safe_num(rack$power_w, 0)
    if (is.finite(rack_power)) power_w <- power_w + rack_power
    reporting <- as.integer(cops_safe_num(rack$power_servers_reporting, 0))
    missing <- as.integer(cops_safe_num(rack$power_servers_missing, 0))
    power_reporting <- power_reporting + reporting
    power_expected <- power_expected + reporting + missing

    origins <- Filter(function(slot) {
      isTRUE(slot$is_origin) && !identical(slot$kind, "empty") &&
        nzchar(cops_or_dash(slot$device, ""))
    }, rack$slots %||% list())
    assets <- assets + length(origins)
    servers <- servers + sum(vapply(origins, function(slot) isTRUE(slot$is_server), logical(1)))
    pdus <- rack$pdu_slots %||% cops_rack_pdu_slots(cops_or_dash(rack$rack, ""))
    pdu_bays <- pdu_bays + length(pdus)
    pdu_assigned <- vapply(pdus, function(pdu) {
      any(nzchar(vapply(pdu[c("device", "amps", "voltage", "phase", "feed", "label")],
                        cops_or_dash, "", dash = "")))
    }, logical(1))
    pdu_devices <- vapply(pdus, function(pdu) nzchar(cops_or_dash(pdu$device, "")), logical(1))
    pdu_configured <- pdu_configured + sum(pdu_assigned)
    pdu_rated <- pdu_rated + sum(vapply(pdus, function(pdu) nzchar(cops_or_dash(pdu$amps, "")), logical(1)))
    assets <- assets + sum(pdu_devices)

    if (!is.null(data$nodes) && length(data$nodes)) {
      for (slot in origins) {
        if (!isTRUE(slot$is_server)) next
        resolved <- cops_resolve_node(slot$device, data$nodes)
        if (is.null(resolved) || resolved %in% seen_nodes) next
        seen_nodes <- c(seen_nodes, resolved)
        live_nodes[[resolved]] <- data$nodes[[resolved]]
      }
    }
  }

  powered_on <- 0L
  powered_off <- 0L
  offline <- 0L
  active_placements <- 0L
  for (node in live_nodes) {
    state <- cops_rack_node_operating_state(node)
    if (identical(state, "on")) powered_on <- powered_on + 1L
    if (identical(state, "off")) powered_off <- powered_off + 1L
    if (identical(state, "offline")) offline <- offline + 1L
    active_placements <- active_placements +
      as.integer(cops_safe_num(node$slurm$active_jobs, 0))
  }

  used_ru <- max(0L, total_ru - free_ru)
  list(
    racks = length(racks), assets = assets, servers = servers,
    used_ru = used_ru, free_ru = free_ru, total_ru = total_ru,
    capacity_percent = if (total_ru > 0) 100 * used_ru / total_ru else NA_real_,
    not_placed = length(data$not_placed %||% list()),
    power_w = power_w, power_reporting = power_reporting,
    power_expected = power_expected,
    power_coverage = if (power_expected > 0) 100 * power_reporting / power_expected else NA_real_,
    powered_on = powered_on, powered_off = powered_off, offline = offline,
    active_placements = active_placements,
    pdu_bays = pdu_bays, pdu_configured = pdu_configured, pdu_rated = pdu_rated
  )
}

#' Generate a base-64 PNG thermal scan covering the displayed rack page.
#' The PNG is sized to the grid aspect and uses a blue-to-red palette with
#' white isotherm contour lines.
cops_racks_thermal_background <- function(page_racks, racks, nodes, cols, rows) {
  cols <- suppressWarnings(as.integer(cols))
  rows <- suppressWarnings(as.integer(rows))
  if (length(page_racks) == 0L || !is.finite(cols) || !is.finite(rows) ||
      cols < 1L || rows < 1L) return(NULL)

  nx <- as.integer(max(24L, 18L * cols, na.rm = TRUE))[1L]
  ny <- as.integer(max(24L, 38L * rows, na.rm = TRUE))[1L]
  if (!is.finite(nx) || !is.finite(ny) || nx < 1L || ny < 1L) return(NULL)
  x <- seq(0, 1, length.out = nx)
  y <- seq(0, 1, length.out = ny)
  Z <- matrix(0, nrow = nx, ncol = ny)

  for (i in seq_along(page_racks)) {
    rack <- racks[[page_racks[[i]]]]
    if (is.null(rack)) next
    col_i <- (i - 1L) %% cols
    row_i <- (i - 1L) %/% cols
    h <- as.integer(cops_or_dash(rack$height, 42L))
    if (h < 1L) h <- 42L
    x0 <- (col_i + 0.5) / cols
    y_base <- row_i / rows
    y_scale <- 1 / rows
    sx <- 1 / (cols * 6)
    sy <- 1 / (rows * 10)

    for (slot in rack$slots %||% list()) {
      if (!isTRUE(slot$is_origin) || !isTRUE(slot$is_server)) next
      device_name <- if (!is.null(slot$device) && is.character(slot$device) && length(slot$device) == 1L) slot$device[1L] else ""
      resolved <- cops_resolve_node(device_name, nodes)
      if (is.null(resolved)) next
      node <- nodes[[resolved]]
      mode_value <- if (!is.null(node) && is.list(node$modes) && "temperature" %in% names(node$modes)) {
        node$modes$temperature
      } else NULL
      value <- if (is.list(mode_value) &&
                   identical(cops_rack_scalar(mode_value$status), "ok") &&
                   is.numeric(mode_value$value) && length(mode_value$value)) {
        suppressWarnings(as.numeric(mode_value$value[1L]))
      } else NA_real_
      frac <- if (is.finite(value)) max(0, min(1, (value - 18) / (45 - 18))) else 0
      if (frac <= 0) next
      y_in <- (h - slot$ru + slot$height / 2) / h
      y0 <- y_base + y_in * y_scale
      dx2 <- ((x - x0) / sx)^2
      dy2 <- ((y - y0) / sy)^2
      Z <- Z + frac * exp(-0.5 * outer(dx2, dy2, "+"))
    }
  }

  Z <- pmin(Z, 1)
  temp <- 18 + 27 * Z
  temp <- pmin(pmax(temp, 18), 45)
  Z_for_image <- temp[, rev(seq_len(ny)), drop = FALSE]
  y_display <- seq(0, 1, length.out = ny)

  tf <- tempfile(fileext = ".png")
  dev_open <- FALSE
  b64 <- tryCatch({
    width <- max(400L, nx * 12L, na.rm = TRUE)
    height <- max(400L, ny * 12L, na.rm = TRUE)
    grDevices::png(tf, width = as.integer(width), height = as.integer(height), bg = "transparent")
    dev_open <- TRUE
    graphics::par(mar = c(0, 0, 0, 0), xaxs = "i", yaxs = "i")
    pal <- COPS_THERMAL_HEATMAP_PALETTE
    if (length(pal) < 2) pal <- grDevices::colorRampPalette(c("#2166ac", "#b2182b"))(101L)
    cols_alpha <- vapply(pal, function(c) {
      rgb <- grDevices::col2rgb(c)[, 1L]
      grDevices::rgb(rgb[1L], rgb[2L], rgb[3L], alpha = 0.55 * 255, maxColorValue = 255)
    }, character(1))
    # Non-linear breaks: put more colour bands in the 18-24°C cold range
    # so differences in the lower temperatures are easier to see.
    breaks <- c(seq(18, 24, length.out = 60),
                seq(24.5, 45, length.out = 42))
    graphics::image(x, y_display, Z_for_image, col = cols_alpha, breaks = breaks,
                    axes = FALSE, ann = FALSE, useRaster = TRUE)
    graphics::contour(x, y_display, Z_for_image, add = TRUE,
                      levels = c(22, 26, 30, 34, 38, 42),
                      col = "#ffffff", lwd = 1.2, drawlabels = FALSE)
    grDevices::dev.off()
    dev_open <- FALSE
    base64enc::base64encode(tf)
  }, finally = {
    if (dev_open) grDevices::dev.off()
    if (file.exists(tf)) unlink(tf)
  })
  if (is.null(b64) || !is.character(b64) || !nzchar(b64)) return(NULL)
  paste0("data:image/png;base64,", b64)
}

cops_rack_mode_nav_ui <- function(active = "overview") {
  groups <- list(
    `Operations` = c(overview = "Overview", slurm = "Scheduler", health = "Health", power_state = "Power state"),
    `Facilities` = c(temperature = "Thermal", power = "Power draw"),
    `Utilization` = c(cpu = "CPU", gpu = "GPU")
  )
  icons <- c(
    overview = "table-cells-large", slurm = "layer-group", health = "heartbeat", power_state = "power-off",
    temperature = "thermometer-half", power = "bolt", cpu = "microchip", gpu = "display"
  )
  div(class = "cops-rack-view-tab-groups", lapply(names(groups), function(group_name) {
    modes <- groups[[group_name]]
    div(class = "cops-rack-view-tab-group",
      span(class = "cops-rack-view-tab-label", group_name),
      div(class = "cops-rack-view-tab-list", lapply(names(modes), function(mode) {
        actionButton(
          paste0("mode_", mode), modes[[mode]], icon = shiny::icon(icons[[mode]]),
          class = paste("btn btn-sm cops-rack-view-tab", if (identical(mode, active)) "active" else NULL),
          title = sprintf("Show rack slots by %s", tolower(modes[[mode]]))
        )
      }))
    )
  }))
}

cops_racks_workspace_ui <- function() {
  div(class = "cops-racks-workspace",
    div(class = "cops-config-hero cops-racks-hero",
      div(class = "cops-config-hero-copy",
        div(class = "cops-config-hero-icon", shiny::icon("server")),
        div(
          div(class = "cops-config-eyebrow", "Physical infrastructure workspace"),
          tags$h2("Racks"),
          tags$p("Navigate physical placement, compare live telemetry, and open any device without leaving the rack floor view.")
        )
      ),
      div(class = "cops-config-hero-side",
        div(class = "cops-config-badges", uiOutput("racks_hero_badges"))
      )
    ),

    div(class = "cops-racks-kpi-strip", uiOutput("racks_kpis")),

    div(class = "cops-racks-view-panel",
      div(class = "cops-racks-view-copy",
        div(class = "cops-racks-panel-icon", shiny::icon("eye")),
        div(tags$h3("Rack view"),
            tags$p("Recommended views are grouped by operator task; each selection recolors the same physical layout."))
      ),
      div(class = "cops-racks-view-nav", uiOutput("mode_buttons"))
    ),

    div(class = "cops-racks-control-panel",
      div(class = "cops-racks-control-group cops-racks-page-controls",
        span(class = "cops-racks-control-label", "Rack pages"),
        div(class = "cops-racks-pagination",
          actionButton("rack_prev", label = NULL, icon = icon("chevron-left"),
                       title = "Previous rack page", class = "cops-ds-btn cops-ds-btn-icon"),
          uiOutput("rack_page_label", inline = TRUE),
          actionButton("rack_next", label = NULL, icon = icon("chevron-right"),
                       title = "Next rack page", class = "cops-ds-btn cops-ds-btn-icon")
        )
      ),
      div(class = "cops-racks-control-group cops-racks-search-control",
        tags$label(`for` = "rack_search", class = "cops-racks-control-label", "Find rack or node"),
        textInput("rack_search", NULL, value = "", placeholder = "KH12 or comp381…")
      ),
      div(class = "cops-racks-control-group cops-racks-layout-controls",
        div(class = "cops-page-size",
          selectInput("rack_page_size", "Racks per page",
                      choices = c("2" = "2", "4" = "4", "6" = "6", "8" = "8"),
                      selected = "8", selectize = FALSE)),
        span(class = "cops-racks-layout-note", "Balanced in 2 rows")
      ),
      div(class = "cops-racks-control-spacer"),
      div(class = "cops-racks-control-group cops-racks-actions",
        actionButton("rack_add_btn", "Add rack", icon = icon("plus"),
                     class = "cops-ds-btn cops-ds-btn-outline"),
        cops_action_button("rack_remove_btn", "Remove rack", icon = icon("minus"),
                     class = "cops-ds-btn cops-ds-btn-outline-danger"),
        downloadButton("rack_pdf_btn", "Color PDF", icon = icon("file-pdf"),
                       class = "cops-ds-btn cops-ds-btn-outline"),
        downloadButton("rack_bw_pdf_btn", "Print PDF", icon = icon("print"),
                       class = "cops-ds-btn cops-ds-btn-outline")
      )
    ),

    div(class = "cops-racks-panel",
      div(class = "cops-racks-panel-head",
        div(class = "cops-racks-panel-title",
          div(class = "cops-racks-panel-icon", shiny::icon("th")),
          div(tags$h3("Physical rack layout"),
              tags$p("Every rack unit is represented. Select a populated device to open its node drawer."))
        ),
        uiOutput("rack_view_context", inline = TRUE)
      ),
      div(class = "cops-racks-panel-body", uiOutput("rack_view"))
    )
  )
}
