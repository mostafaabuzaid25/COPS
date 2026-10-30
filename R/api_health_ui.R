# R/api_health_ui.R — Config > API Health diagnostics panel.
#
# Renders the composed metrics + dependency payload built by
# cops_api_metrics_payload() (R/read_models.R) — the same data the
# config:admin-gated GET /api/v1/metrics route serves API clients.
# Read-only: this panel never mutates state.

.cops_health_pill <- function(status) {
  st <- tolower(cops_or_dash(status, ""))
  cls <- if (identical(st, "ok")) "cops-pill cops-pill-good"
    else if (identical(st, "error")) "cops-pill cops-pill-bad"
    else "cops-pill cops-pill-muted"
  tags$span(class = cls, cops_display_label(cops_or_dash(st, "?")))
}

.cops_health_kpi <- function(value, label, hint = "") {
  div(class = "cops-kpi",
      div(class = "cops-kpi-value", value),
      div(class = "cops-kpi-label", label),
      if (nzchar(hint)) div(class = "cops-muted", hint))
}

.cops_health_table <- function(headers, rows) {
  if (!length(rows)) return(div(class = "cops-muted", "No data yet."))
  div(class = "cops-config-table-wrap",
    tags$table(class = "cops-config-table",
      tags$thead(tags$tr(lapply(headers, tags$th))),
      tags$tbody(lapply(rows, function(r)
        tags$tr(lapply(r, function(cell)
          tags$td(if (inherits(cell, "shiny.tag") ||
                      inherits(cell, "shiny.tag.list")) cell
                  else as.character(cell))))))))
}

#' Full API Health workspace — Config tab, gated by config:admin.
#' `payload` is a cops_api_metrics_payload() snapshot captured at render.
cops_api_health_ui <- function(payload) {
  p <- payload %||% list()
  lim <- p$limits %||% list()
  fmt_mb <- function(b) {
    v <- suppressWarnings(as.numeric(b))
    if (is.na(v)) "—" else sprintf("%.1f MB", v / 1048576)
  }

  overview <- div(class = "cops-kpi-row",
    .cops_health_kpi(format(p$requests %||% 0L, big.mark = ","), "Requests"),
    .cops_health_kpi(format(p$errors %||% 0L, big.mark = ","), "Errors"),
    .cops_health_kpi(format(p$rate_limited %||% 0L, big.mark = ","),
                     "Rate-limited"),
    .cops_health_kpi(format(p$slow_requests %||% 0L, big.mark = ","),
                     sprintf("Slow (>=%sms)", lim$slow_ms %||% "?")),
    .cops_health_kpi(sprintf("%ss", p$uptime_s %||% "?"), "Uptime"),
    .cops_health_kpi(fmt_mb(p$bytes_sent), "Bytes sent"))

  deps <- p$dependencies %||% list()
  dep_rows <- lapply(names(deps), function(nm) {
    d <- deps[[nm]]
    detail <- paste(c(d$detail,
      if (!is.null(d$assets)) sprintf("assets=%s", d$assets),
      if (!is.null(d$last_heartbeat) && nzchar(d$last_heartbeat %||% ""))
        sprintf("last heartbeat %s", d$last_heartbeat),
      if (!is.null(d$generation) && nzchar(d$generation %||% ""))
        sprintf("generation %s", d$generation),
      if (!is.null(d$age_s) && !is.na(d$age_s))
        sprintf("age %ss", d$age_s),
      if (!is.null(d$backlog_oldest) && nzchar(d$backlog_oldest %||% ""))
        sprintf("oldest backlog %s", d$backlog_oldest),
      paste(sprintf("%s=%s", setdiff(names(d), c(
          "status", "ms", "detail", "assets", "last_heartbeat",
          "generation", "age_s", "backlog_oldest")),
        d[setdiff(names(d), c("status", "ms", "detail", "assets",
          "last_heartbeat", "generation", "age_s",
          "backlog_oldest"))]), collapse = " ")),
      collapse = "  ")
    list(cops_display_label(nm), .cops_health_pill(d$status),
         sprintf("%s ms", cops_or_dash(d$ms, "?")), trimws(detail))
  })

  routes <- p$routes %||% list()
  route_rows <- lapply(names(routes)[order(names(routes))], function(rt) {
    e <- routes[[rt]]
    list(rt, format(e$requests %||% 0L, big.mark = ","),
         format(e$errors %||% 0L, big.mark = ","),
         sprintf("%.1f", as.numeric(e$mean_ms %||% 0)),
         sprintf("%.1f", as.numeric(e$p50_ms %||% 0)),
         sprintf("%.1f", as.numeric(e$p95_ms %||% 0)),
         sprintf("%.1f", as.numeric(e$p99_ms %||% 0)))
  })

  jobs <- p$jobs %||% list()
  job_row <- if (length(jobs) && is.null(jobs$error)) {
    div(class = "cops-kpi-row",
      .cops_health_kpi(format(jobs$jobs_queued %||% 0L), "Queued"),
      .cops_health_kpi(format(jobs$jobs_running %||% 0L), "Running"),
      .cops_health_kpi(format(jobs$jobs_failed %||% 0L), "Failed"),
      .cops_health_kpi(
        sprintf("%s/%s", jobs$worker_active %||% "?", jobs$worker_capacity %||% "?"),
        "Workers"),
      .cops_health_kpi(sprintf("%sms", jobs$queue_wait_ms_avg %||% 0),
                       "Avg queue wait"),
      .cops_health_kpi(format(jobs$events_written %||% 0L, big.mark = ","),
                       "Events"))
  } else div(class = "cops-muted",
             cops_or_dash(jobs$error, "job engine metrics unavailable"))

  lim_note <- sprintf(paste0(
    "Active request limits: body <= %d bytes, mutations <= %d per %ds ",
    "(env COPS_API_MAX_BODY / COPS_API_MUTATE_LIMIT / ",
    "COPS_API_MUTATE_WINDOW)."),
    as.integer(lim$max_body_bytes %||% 0L),
    as.integer(lim$mutate_rate$limit %||% 0L),
    as.integer(lim$mutate_rate$window %||% 0L))

  cops_config_workspace(
    "API Health",
    "In-process /api/v1 request metrics, per-route latency percentiles, error counters, and dependency health — the same payload as GET /api/v1/metrics (config:admin).",
    icon_name = "heart-pulse",
    eyebrow = "Service diagnostics",
    badges = tagList(
      cops_config_badge("In-process", "gauge-high", "info"),
      cops_config_badge("config:admin", "lock", "neutral"),
      cops_config_badge("Read-only", "eye", "good")),
    cops_config_panel(
      "Request overview",
      subtitle = lim_note,
      icon_name = "gauge-high",
      overview,
      div(class = "cops-muted",
          sprintf("Metrics composed at %s — in-process counters since startup; no data is fabricated when a probe fails.",
                  format(Sys.time(), "%Y-%m-%d %H:%M:%S"))),
      div(class = "cops-config-panel-footer",
          cops_action_button("api_health_refresh", "Refresh",
                             icon = icon("sync"),
                             class = "btn btn-sm btn-default"))),
    cops_config_panel(
      "Dependencies",
      subtitle = "Registry, auth runtime, collector snapshot, and notification outbox probes — each is a bounded read measured in ms.",
      icon_name = "plug-circle-check",
      .cops_health_table(c("Dependency", "Status", "Probe", "Detail"),
                         dep_rows)),
    cops_config_panel(
      "Route latency",
      subtitle = "Requests, error counts, and mean/p50/p95/p99 ms per registered route (in-process counters since startup).",
      icon_name = "route",
      .cops_health_table(c("Route", "Requests", "Errors", "Mean ms",
                           "p50 ms", "p95 ms", "p99 ms"), route_rows)),
    cops_config_panel(
      "Job engine",
      subtitle = "Queue depth, worker saturation, and average queue/exec timing.",
      icon_name = "list-check",
      job_row))
}
