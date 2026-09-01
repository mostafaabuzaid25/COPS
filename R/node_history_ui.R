# =============================================================================
# node_history_ui.R — node live-history and COPS Time Machine presentation
# =============================================================================

cops_history_metric_catalog <- function() {
  list(
    cpu_pct = list(label = "CPU usage", unit = "%", color = "#2f7df4", floor = 0, ceiling = 100),
    memory_pct = list(label = "Memory usage", unit = "%", color = "#7559e8", floor = 0, ceiling = 100),
    load_1 = list(label = "Load (1 minute)", unit = "", color = "#2aa876", floor = 0),
    power_w = list(label = "Server power", unit = " W", color = "#e28a19", floor = 0),
    inlet_temp_c = list(label = "Inlet temperature", unit = " °C", color = "#17a5a5"),
    cpu_temp_c = list(label = "CPU temperature (max)", unit = " °C", color = "#e05260"),
    gpu_util_pct = list(label = "GPU utilization", unit = "%", color = "#9a5ce5", floor = 0, ceiling = 100),
    gpu_temp_c = list(label = "GPU temperature (max)", unit = " °C", color = "#d44e79"),
    gpu_power_w = list(label = "GPU power", unit = " W", color = "#bd7610", floor = 0),
    active_jobs = list(label = "Active jobs", unit = "", color = "#2787bd", floor = 0)
  )
}

cops_history_range_seconds <- function(value) {
  switch(as.character(value),
    "1h" = 3600L, "6h" = 21600L, "24h" = 86400L,
    "7d" = 604800L, "30d" = 2592000L, 86400L)
}

cops_history_format_bytes <- function(bytes) {
  value <- suppressWarnings(as.numeric(bytes)[1L])
  if (!is.finite(value) || value <= 0) return("0 B")
  units <- c("B", "KB", "MB", "GB", "TB")
  power <- min(length(units) - 1L, floor(log(value, 1024)))
  sprintf(if (power >= 3L) "%.2f %s" else "%.1f %s", value / 1024^power, units[power + 1L])
}

cops_history_time_ago <- function(epoch, now = Sys.time()) {
  value <- suppressWarnings(as.numeric(epoch)[1L])
  if (!is.finite(value)) return("no observations")
  seconds <- max(0, as.numeric(now) - value)
  if (seconds < 60) return(sprintf("%d sec ago", round(seconds)))
  if (seconds < 3600) return(sprintf("%d min ago", round(seconds / 60)))
  if (seconds < 86400) return(sprintf("%.1f hr ago", seconds / 3600))
  sprintf("%.1f days ago", seconds / 86400)
}

cops_history_chart_svg <- function(history, metric = "cpu_pct") {
  catalog <- cops_history_metric_catalog()
  spec <- catalog[[metric]]
  if (is.null(spec)) { metric <- "cpu_pct"; spec <- catalog[[metric]] }
  if (is.null(history) || !nrow(history) || !metric %in% names(history)) {
    return(tagList(
      div(class = "cops-node-history-chart-head",
        div(strong(spec$label), span("0 recorded points"))),
      div(class = "cops-node-history-empty cops-node-history-no-samples",
        icon("chart-line"), strong("No samples"))))
  }
  values <- suppressWarnings(as.numeric(history[[metric]]))
  epochs <- suppressWarnings(as.numeric(history$observed_epoch))
  keep <- is.finite(values) & is.finite(epochs)
  values <- values[keep]; epochs <- epochs[keep]
  if (!length(values)) {
    return(tagList(
      div(class = "cops-node-history-chart-head",
        div(strong(spec$label), span("0 recorded points"))),
      div(class = "cops-node-history-empty cops-node-history-no-samples",
        icon("chart-line"), strong("No samples"))))
  }
  # Duplicate a single point so a visible trace is rendered while history grows.
  if (length(values) == 1L) {
    epochs <- c(epochs[1L] - 1, epochs[1L]); values <- rep(values, 2L)
  }
  width <- 1000; height <- 300
  left <- 68; right <- 22; top <- 24; bottom <- 48
  xmin <- min(epochs); xmax <- max(epochs)
  if (xmin == xmax) xmax <- xmin + 1
  ymin <- min(values); ymax <- max(values)
  if (!is.null(spec$floor)) ymin <- min(ymin, spec$floor)
  if (!is.null(spec$ceiling)) ymax <- max(ymax, spec$ceiling)
  if (ymin == ymax) { spread <- max(1, abs(ymin) * .1); ymin <- ymin - spread; ymax <- ymax + spread }
  pad <- if (is.null(spec$floor) && is.null(spec$ceiling)) (ymax - ymin) * .08 else 0
  ymin <- ymin - pad; ymax <- ymax + pad
  x <- left + (epochs - xmin) / (xmax - xmin) * (width - left - right)
  y <- top + (ymax - values) / (ymax - ymin) * (height - top - bottom)
  points <- paste(sprintf("%.1f,%.1f", x, y), collapse = " ")
  area <- paste0(sprintf("%.1f,%.1f ", left, height - bottom), points, " ",
                 sprintf("%.1f,%.1f", width - right, height - bottom))
  y_ticks <- seq(ymin, ymax, length.out = 5L)
  y_pos <- top + (ymax - y_ticks) / (ymax - ymin) * (height - top - bottom)
  x_ticks <- seq(xmin, xmax, length.out = 3L)
  x_pos <- left + (x_ticks - xmin) / (xmax - xmin) * (width - left - right)
  fmt_value <- function(value) paste0(format(round(value, if (abs(value) < 10) 1 else 0), trim = TRUE), spec$unit)
  fmt_time <- function(value) format(as.POSIXct(value, origin = "1970-01-01", tz = "UTC"),
                                     if ((xmax - xmin) > 86400) "%b %d\n%H:%M" else "%H:%M", tz = "America/New_York")
  tagList(
    div(class = "cops-node-history-chart-head",
      div(strong(spec$label), span(sprintf("%d recorded points", sum(keep)))),
      div(class = "cops-node-history-chart-stats",
        span("LATEST ", strong(fmt_value(tail(values, 1L)))),
        span("AVG ", strong(fmt_value(mean(values)))),
        span("MAX ", strong(fmt_value(max(values)))))),
    tags$svg(class = "cops-node-history-chart", viewBox = sprintf("0 0 %d %d", width, height),
      role = "img", `aria-label` = paste(spec$label, "history chart"),
      lapply(seq_along(y_ticks), function(i) tagList(
        tags$line(class = "cops-history-grid", x1 = left, y1 = y_pos[i],
                  x2 = width - right, y2 = y_pos[i]),
        tags$text(class = "cops-history-axis-label", x = left - 10, y = y_pos[i] + 4,
                  `text-anchor` = "end", fmt_value(y_ticks[i]))
      )),
      lapply(seq_along(x_ticks), function(i)
        tags$text(class = "cops-history-axis-label", x = x_pos[i], y = height - 18,
                  `text-anchor` = if (i == 1L) "start" else if (i == length(x_ticks)) "end" else "middle",
                  gsub("\n", " ", fmt_time(x_ticks[i])))),
      tags$polygon(class = "cops-history-area", points = area,
                   style = sprintf("fill:%s", spec$color)),
      tags$polyline(class = "cops-history-line", points = points,
                    style = sprintf("stroke:%s", spec$color)),
      if (length(values) <= 100L) lapply(seq_along(values), function(i)
        tags$circle(class = "cops-history-point", cx = x[i], cy = y[i], r = 3,
                    style = sprintf("fill:%s", spec$color),
                    tags$title(sprintf("%s · %s", fmt_time(epochs[i]), fmt_value(values[i]))))) else NULL
    )
  )
}

#' Render every metric formerly offered by the dropdown as a compact card.
#' One live dataset drives all cards, so charts cannot drift to different
#' ranges or refresh cycles. Metrics without evidence retain their position as
#' quiet no-sample cards rather than disappearing or showing a failure.
cops_history_dashboard_ui <- function(history) {
  catalog <- cops_history_metric_catalog()
  div(class = "cops-node-history-dashboard",
    lapply(names(catalog), function(metric) {
      div(class = "cops-node-history-chart-card",
          cops_history_chart_svg(history, metric))
    }))
}

cops_tab_history <- function(node) {
  tagList(
    div(class = "cops-node-history-workspace",
      div(class = "cops-node-history-intro",
        div(class = "cops-node-history-intro-icon", icon("clock-rotate-left")),
        div(
          div(class = "cops-node-eyebrow", "OBSERVABILITY · TIME MACHINE"),
          h3("Live history and restore points"),
          p("Explore recorded node telemetry or preview a previous fleet observation. Restore changes the COPS display cache only; it never changes the server, scheduler, firmware, or power state.")),
        div(class = "cops-node-history-live", span(class = "cops-live-dot"), "LIVE HISTORY")),
      uiOutput("node_history_summary"),
      div(class = "cops-node-history-panel",
        div(class = "cops-node-history-toolbar",
          div(class = "cops-node-history-heading",
            h4("Live telemetry dashboard"),
            p("All available trends share one time window and refresh from completed collection snapshots.")),
          div(class = "cops-node-history-controls",
            selectInput("node_history_range", "Window",
                        choices = c("Last hour"="1h", "Last 6 hours"="6h", "Last 24 hours"="24h",
                                    "Last 7 days"="7d", "Last 30 days"="30d"),
                        selected = "24h", width = "170px"),
            actionButton("node_history_refresh", "REFRESH", icon = icon("rotate"),
                         class = "btn btn-sm btn-default"))),
        uiOutput("node_history_chart")),
      div(class = "cops-node-time-machine-grid",
        div(class = "cops-node-history-panel",
          div(class = "cops-node-history-heading",
            h4("Restore-point timeline"),
            p("Compressed, full-fleet COPS observations retained on a bounded schedule.")),
          uiOutput("node_restore_point_list")),
        div(class = "cops-node-history-panel",
          div(class = "cops-node-history-heading",
            h4("Historical node preview"),
            p(paste("Inspect", cops_snapshot_scalar(node$node, "this node"),
                    "inside the selected restore point before taking action."))),
          uiOutput("node_history_preview"),
          div(class = "cops-node-time-machine-actions",
            actionButton("node_snapshot_capture", "CAPTURE RESTORE POINT", icon = icon("camera"),
                         class = "btn btn-sm btn-default"),
            actionButton("node_restore_request", "RESTORE COPS SNAPSHOT", icon = icon("clock-rotate-left"),
                         class = "btn btn-sm btn-warning"))))
    )
  )
}
