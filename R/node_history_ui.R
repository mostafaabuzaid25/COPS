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

cops_format_timestamp_12h <- function(ts, fallback = ts, tz = "America/New_York") {
  epoch <- suppressWarnings(as.numeric(
    cops_snapshot_epoch(ts, fallback = as.POSIXct(NA, tz = "UTC"))))
  if (!is.finite(epoch)) return(as.character(fallback))
  value <- as.POSIXct(epoch, origin = "1970-01-01", tz = "UTC")
  format(value, "%b %d, %Y · %I:%M %p %Z", tz = tz)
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

cops_history_chart_svg <- function(history, metric = "cpu_pct", zoom = FALSE) {
  catalog <- cops_history_metric_catalog()
  spec <- catalog[[metric]]
  if (is.null(spec)) { metric <- "cpu_pct"; spec <- catalog[[metric]] }
  no_samples <- function() {
    tagList(
      div(class = "cops-node-history-chart-head",
        div(strong(spec$label), span("0 recorded points"))),
      div(class = "cops-node-history-empty cops-node-history-no-samples",
        icon("chart-line"), strong("No samples")))
  }
  if (is.null(history) || !nrow(history) || !metric %in% names(history)) return(no_samples())
  values <- suppressWarnings(as.numeric(history[[metric]]))
  epochs <- suppressWarnings(as.numeric(history$observed_epoch))
  keep <- is.finite(values) & is.finite(epochs)
  values <- values[keep]; epochs <- epochs[keep]
  if (!length(values)) return(no_samples())
  # Duplicate a single point so a visible trace is rendered while history grows.
  if (length(values) == 1L) {
    epochs <- c(epochs[1L] - 1, epochs[1L]); values <- rep(values, 2L)
  }
  width <- if (zoom) 1200 else 1000
  height <- if (zoom) 520 else 300
  left <- if (zoom) 96 else 68
  right <- if (zoom) 34 else 22
  top <- if (zoom) 36 else 24
  bottom <- if (zoom) 78 else 48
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
  y_ticks <- seq(ymin, ymax, length.out = if (zoom) 6L else 5L)
  y_pos <- top + (ymax - y_ticks) / (ymax - ymin) * (height - top - bottom)
  x_ticks <- seq(xmin, xmax, length.out = if (zoom) 6L else 3L)
  x_pos <- left + (x_ticks - xmin) / (xmax - xmin) * (width - left - right)
  fmt_value <- function(value) paste0(format(round(value, if (abs(value) < 10) 1 else 0), trim = TRUE), spec$unit)
  fmt_axis <- function(value) format(as.POSIXct(value, origin = "1970-01-01", tz = "UTC"),
                                     if ((xmax - xmin) > 86400) "%b %d · %I:%M %p" else "%I:%M %p",
                                     tz = "America/New_York")
  fmt_point <- function(value) format(as.POSIXct(value, origin = "1970-01-01", tz = "UTC"),
                                      "%b %d, %Y · %I:%M:%S %p %Z", tz = "America/New_York")
  label_class <- if (zoom) "cops-history-axis-label cops-history-axis-label-lg" else "cops-history-axis-label"
  mark_limit <- if (zoom) 400L else 100L
  mark_idx <- if (length(values) <= mark_limit) seq_along(values)
              else unique(round(seq(1, length(values), length.out = mark_limit)))
  point_r <- if (zoom) 5 else 3
  tagList(
    div(class = "cops-node-history-chart-head",
      div(strong(spec$label), span(sprintf("%d recorded points", sum(keep)))),
      div(class = "cops-node-history-chart-stats",
        span("LATEST ", strong(fmt_value(tail(values, 1L)))),
        span("AVG ", strong(fmt_value(mean(values)))),
        span("MAX ", strong(fmt_value(max(values)))))),
    tags$svg(class = trimws(paste("cops-node-history-chart", if (zoom) "cops-node-history-chart-lg" else "")),
      viewBox = sprintf("0 0 %d %d", width, height),
      role = "img", `aria-label` = paste(spec$label, "history chart"),
      lapply(seq_along(y_ticks), function(i) tagList(
        tags$line(class = "cops-history-grid", x1 = left, y1 = y_pos[i],
                  x2 = width - right, y2 = y_pos[i]),
        tags$text(class = label_class, x = left - 10, y = y_pos[i] + 4,
                  `text-anchor` = "end", fmt_value(y_ticks[i]))
      )),
      lapply(seq_along(x_ticks), function(i)
        tags$text(class = label_class, x = x_pos[i], y = height - (if (zoom) 30 else 18),
                  `text-anchor` = if (i == 1L) "start" else if (i == length(x_ticks)) "end" else "middle",
                  fmt_axis(x_ticks[i]))),
      if (zoom) tags$text(class = label_class, x = 16,
                        y = top + (height - top - bottom) / 2,
                        transform = sprintf("rotate(-90 16 %s)", top + (height - top - bottom) / 2),
                        `text-anchor` = "middle", spec$label) else NULL,
      tags$polygon(class = "cops-history-area", points = area,
                   style = sprintf("fill:%s", spec$color)),
      tags$polyline(class = "cops-history-line", points = points,
                    style = sprintf("stroke:%s", spec$color)),
      lapply(mark_idx, function(i) tagList(
        tags$circle(class = "cops-history-point", cx = x[i], cy = y[i], r = point_r,
                    style = sprintf("fill:%s", spec$color),
                    tags$title(sprintf("%s · %s", fmt_point(epochs[i]), fmt_value(values[i])))),
        if (zoom) tags$circle(class = "cops-history-hit", cx = x[i], cy = y[i], r = 11,
                              fill = "transparent",
                              `data-time` = fmt_point(epochs[i]),
                              `data-value` = fmt_value(values[i]),
                              onclick = "copsHistoryPointCallout(this)",
                              tags$title(sprintf("%s · %s", fmt_point(epochs[i]), fmt_value(values[i])))) else NULL))
    )
  )
}

#' Combined multi-metric chart — up to two series on one shared timeline
#' with independent left/right Y axes so unlike units (e.g. load vs
#' memory %) can be read from a single graph.
cops_history_chart_svg_multi <- function(history, metrics = c("load_1", "memory_pct")) {
  catalog <- cops_history_metric_catalog()
  metrics <- intersect(metrics, names(catalog))
  if (!length(metrics)) return(NULL)
  if (is.null(history) || !nrow(history)) {
    return(tagList(
      div(class = "cops-node-history-chart-head",
          div(strong("Resource usage"), span("0 recorded points"))),
      div(class = "cops-node-history-empty cops-node-history-no-samples",
          icon("chart-line"), strong("No samples"))))
  }
  series <- lapply(metrics, function(m) {
    spec <- catalog[[m]]
    values <- suppressWarnings(as.numeric(history[[m]]))
    epochs <- suppressWarnings(as.numeric(history$observed_epoch))
    keep <- is.finite(values) & is.finite(epochs)
    v <- values[keep]; e <- epochs[keep]
    # Skip before min()/max() — an all-missing metric otherwise emits
    # Inf/-Inf warnings on every render and builds a junk axis.
    if (!length(v)) return(NULL)
    if (length(v) == 1L) { e <- c(e[1L] - 1, e[1L]); v <- rep(v, 2L) }
    ymin <- min(v); ymax <- max(v)
    if (!is.null(spec$floor)) ymin <- min(ymin, spec$floor)
    if (!is.null(spec$ceiling)) ymax <- max(ymax, spec$ceiling)
    if (ymin == ymax) { sp <- max(1, abs(ymin) * .1); ymin <- ymin - sp; ymax <- ymax + sp }
    pad <- if (is.null(spec$floor) && is.null(spec$ceiling)) (ymax - ymin) * .08 else 0
    list(metric = m, spec = spec, values = v, epochs = e,
         ymin = ymin - pad, ymax = ymax + pad)
  })
  series <- Filter(function(s) !is.null(s) && length(s$values) > 0, series)
  if (!length(series)) {
    return(tagList(
      div(class = "cops-node-history-chart-head",
          div(strong("Resource usage"), span("0 recorded points"))),
      div(class = "cops-node-history-empty cops-node-history-no-samples",
          icon("chart-line"), strong("No samples"))))
  }
  width <- 1000; height <- 320
  left <- 68; right <- if (length(series) > 1L) 68 else 22
  top <- 24; bottom <- 48
  all_epochs <- unlist(lapply(series, function(s) s$epochs))
  xmin <- min(all_epochs); xmax <- max(all_epochs)
  if (xmin == xmax) xmax <- xmin + 1
  x_for <- function(ep) left + (ep - xmin) / (xmax - xmin) * (width - left - right)
  y_for <- function(s, v) top + (s$ymax - v) / (s$ymax - s$ymin) * (height - top - bottom)
  fmt_value <- function(s, value)
    paste0(format(round(value, if (abs(value) < 10) 1 else 0), trim = TRUE), s$spec$unit)
  fmt_axis <- function(value) format(
    as.POSIXct(value, origin = "1970-01-01", tz = "UTC"),
    if ((xmax - xmin) > 86400) "%b %d · %I:%M %p" else "%I:%M %p",
    tz = "America/New_York")
  fmt_point <- function(value) format(
    as.POSIXct(value, origin = "1970-01-01", tz = "UTC"),
    "%b %d, %Y · %I:%M:%S %p %Z", tz = "America/New_York")
  x_ticks <- seq(xmin, xmax, length.out = 3L)
  x_pos <- x_for(x_ticks)
  axis_for <- function(s, anchor_side) {
    y_ticks <- seq(s$ymin, s$ymax, length.out = 5L)
    y_pos <- y_for(s, y_ticks)
    lapply(seq_along(y_ticks), function(i)
      tags$text(class = "cops-history-axis-label",
        x = if (anchor_side == "left") left - 10 else width - right + 10,
        y = y_pos[i] + 4,
        `text-anchor` = if (anchor_side == "left") "end" else "start",
        fmt_value(s, y_ticks[i])))
  }
  mark_limit <- 100L
  tagList(
    div(class = "cops-node-history-chart-head",
      div(strong("Resource usage"), span(sprintf("%d recorded points", nrow(history)))),
      div(class = "cops-node-history-chart-stats",
        lapply(series, function(s) tagList(
          span(class = "cops-history-legend-chip",
               style = sprintf("--series-color:%s", s$spec$color),
               s$spec$label),
          span("LATEST ", strong(fmt_value(s, tail(s$values, 1L)))),
          span("MAX ", strong(fmt_value(s, max(s$values)))))))),
    tags$svg(class = "cops-node-history-chart",
      viewBox = sprintf("0 0 %d %d", width, height),
      role = "img",
      `aria-label` = paste(paste(lapply(series, function(s) s$spec$label),
                                 collapse = " + "), "history chart"),
      lapply(seq(0, 1, length.out = 5L), function(f)
        tags$line(class = "cops-history-grid", x1 = left,
                  y1 = top + f * (height - top - bottom),
                  x2 = width - right,
                  y2 = top + f * (height - top - bottom))),
      axis_for(series[[1L]], "left"),
      if (length(series) > 1L) axis_for(series[[2L]], "right") else NULL,
      lapply(seq_along(x_ticks), function(i)
        tags$text(class = "cops-history-axis-label", x = x_pos[i],
                  y = height - 18,
                  `text-anchor` = if (i == 1L) "start" else if (i == length(x_ticks)) "end" else "middle",
                  fmt_axis(x_ticks[i]))),
      lapply(series, function(s) {
        x <- x_for(s$epochs); y <- y_for(s, s$values)
        points <- paste(sprintf("%.1f,%.1f", x, y), collapse = " ")
        mark_idx <- if (length(s$values) <= mark_limit) seq_along(s$values)
                    else unique(round(seq(1, length(s$values), length.out = mark_limit)))
        tagList(
          tags$polyline(class = "cops-history-line", points = points,
                        style = sprintf("stroke:%s", s$spec$color)),
          lapply(mark_idx, function(i)
            tags$circle(class = "cops-history-point", cx = x[i], cy = y[i],
                        r = 3, style = sprintf("fill:%s", s$spec$color),
                        tags$title(sprintf("%s · %s %s", fmt_point(s$epochs[i]),
                                           s$spec$label,
                                           fmt_value(s, s$values[i]))))))
      })
    )
  )
}

#' Positions a floating callout inside the zoomed history modal.
#' Emitted once (guarded) with the dashboard and again inside the modal so the
#' handler exists regardless of when the modal content is injected.
cops_history_callout_script <- function() {
  tags$script(HTML("
    if (!window.copsHistoryPointCallout) {
      window.copsHistoryPointCallout = function(el) {
        var box = document.getElementById('cops-history-callout');
        if (!box) return;
        var body = el.closest('.cops-history-zoom-body');
        var er = el.getBoundingClientRect();
        var br = body ? body.getBoundingClientRect() : { left: 0, top: 0, width: 0 };
        box.innerHTML = '<strong>' + (el.getAttribute('data-value') || '') + '</strong>' +
                        '<span>' + (el.getAttribute('data-time') || '') + '</span>';
        box.style.display = 'block';
        var bw = box.offsetWidth, bh = box.offsetHeight;
        var left = er.left - br.left + er.width / 2 - bw / 2;
        var top = er.top - br.top - bh - 10;
        left = Math.max(6, Math.min(left, br.width - bw - 6));
        if (top < 4) top = er.top - br.top + er.height + 10;
        box.style.left = left + 'px';
        box.style.top = top + 'px';
      };
    }
  "))
}

#' Render every metric formerly offered by the dropdown as a compact card.
#' One live dataset drives all cards, so charts cannot drift to different
#' ranges or refresh cycles. Metrics without evidence retain their position as
#' quiet no-sample cards rather than disappearing or showing a failure.
#' Clicking a card opens a zoomed callout modal for that metric.
cops_history_dashboard_ui <- function(history) {
  catalog <- cops_history_metric_catalog()
  div(class = "cops-node-history-dashboard",
    lapply(names(catalog), function(metric) {
      label <- catalog[[metric]]$label
      div(class = "cops-node-history-chart-card cops-history-clickable",
          role = "button", tabindex = "0",
          `aria-label` = sprintf("Open %s history chart", label),
          onclick = sprintf("Shiny.setInputValue('node_history_zoom','%s',{priority:'event'});", metric),
          onkeydown = sprintf("if(event.key==='Enter'||event.key===' '){event.preventDefault();Shiny.setInputValue('node_history_zoom','%s',{priority:'event'});}", metric),
          cops_history_chart_svg(history, metric))
    }),
    cops_history_callout_script())
}

#' Zoomed history overlay rendered inside the node drawer (not a Bootstrap
#' modal — showModal would replace the drawer modal entirely). Closing it
#' simply removes the overlay, so the user lands back on the Live history tab.
cops_history_zoom_ui <- function(history, metric) {
  catalog <- cops_history_metric_catalog()
  spec <- catalog[[metric]]
  if (is.null(spec)) spec <- catalog[["cpu_pct"]]
  close_js <- "if (window.Shiny && Shiny.setInputValue) Shiny.setInputValue('node_history_zoom_close', Math.random(), {priority:'event'});"
  div(class = "cops-history-zoom-overlay", id = "cops-history-zoom-overlay",
    role = "dialog", `aria-modal` = "true",
    `aria-label` = paste(spec$label, "zoomed history"),
    onclick = paste0("if (event.target === this) {", close_js, "}"),
    div(class = "cops-history-zoom-dialog",
      div(class = "cops-history-zoom-bar",
        div(class = "cops-history-zoom-title", icon("chart-line"), spec$label),
        tags$button(type = "button", class = "cops-history-zoom-close",
          `aria-label` = "Close zoomed history", onclick = close_js,
          icon("xmark"))),
      div(class = "cops-history-zoom-hint", icon("magnifying-glass"),
          "Zoomed view — click any point for an exact reading. Press Esc or click outside the panel to close."),
      div(class = "cops-history-zoom-body",
        cops_history_chart_svg(history, metric, zoom = TRUE),
        div(class = "cops-history-callout", id = "cops-history-callout"))),
    cops_history_callout_script(),
    # Capture-phase Esc handler: bound before Bootstrap's bubble-phase modal
    # dismissal so Esc closes only this overlay, never the drawer underneath.
    tags$script(HTML("
      if (!window.copsHistoryZoomEscBound) {
        window.copsHistoryZoomEscBound = true;
        document.addEventListener('keydown', function(e) {
          if (e.key === 'Escape' && document.getElementById('cops-history-zoom-overlay')) {
            e.stopPropagation();
            if (window.Shiny && Shiny.setInputValue) {
              Shiny.setInputValue('node_history_zoom_close', Math.random(), {priority:'event'});
            }
          }
        }, true);
      }
    ")))
}

cops_tab_history <- function(node) {
  tagList(
    div(class = "cops-node-history-workspace",
      div(class = "cops-node-history-intro",
        div(class = "cops-node-history-intro-icon", icon("chart-line")),
        div(
          div(class = "cops-node-eyebrow", "OBSERVABILITY"),
          h3("Live history"),
          p("Explore recorded node telemetry trends. Restore points and Time Machine are controlled from the main app bar.")),
        div(class = "cops-node-history-live", span(class = "cops-live-dot"), "LIVE HISTORY")),
      uiOutput("node_history_summary"),
      cops_disclosure("Live telemetry dashboard", open = TRUE,
        class = "cops-node-history-panel",
        div(class = "cops-node-history-toolbar",
          div(class = "cops-node-history-heading",
            p("All available trends share one time window and refresh from completed collection snapshots.")),
          div(class = "cops-node-history-controls",
            selectInput("node_history_range", "Window",
                        choices = c("Last hour"="1h", "Last 6 hours"="6h", "Last 24 hours"="24h",
                                    "Last 7 days"="7d", "Last 30 days"="30d"),
                        selected = "24h", width = "170px"),
            cops_action_button("node_history_refresh", "REFRESH", icon = icon("rotate"),
                         class = "btn btn-sm btn-default"))),
        uiOutput("node_history_chart")),
    )
  )
}
