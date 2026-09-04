# Streaming FETCH DATA progress shell. Values are updated in place by
# www/fetch-progress.js so rapid collector events never rebuild the Config tab.

cops_fetch_progress_shell_ui <- function() {
  phase <- function(key, index, label) {
    shiny::tags$li(
      class = "cops-fetch-phase", `data-phase` = key, `data-index` = index,
      shiny::tags$span(class = "cops-fetch-phase-dot", index),
      shiny::tags$span(class = "cops-fetch-phase-label", label)
    )
  }
  kpi <- function(id, label, tone = "") {
    shiny::tags$div(
      class = paste("cops-fetch-kpi", tone),
      shiny::tags$span(class = "cops-fetch-kpi-label", label),
      shiny::tags$strong(id = paste0("cops_fetch_", id), class = "cops-fetch-kpi-value", "—")
    )
  }

  shiny::tags$section(
    id = "cops_fetch_stream", class = "cops-fetch-panel is-idle", hidden = "hidden",
    role = "region", `aria-label` = "Data collection progress",
    shiny::tags$header(
      class = "cops-fetch-header",
      shiny::tags$div(class = "cops-fetch-splash", `aria-hidden` = "true",
        shiny::tags$img(
          id = "cops_fetch_splash_mark",
          src = paste0("brand/logos/svg/cops-mark-animated.svg?v=",
                       as.integer(file.info("www/brand/logos/svg/cops-mark-animated.svg")$mtime)),
          class = "cops-fetch-splash-mark", alt = "")),
      shiny::tags$div(class = "cops-fetch-heading",
        shiny::tags$div(class = "cops-fetch-eyebrow", "Live collection pipeline"),
        shiny::tags$h3(id = "cops_fetch_title", "Preparing data collection"),
        shiny::tags$p(id = "cops_fetch_phase", "Waiting for collector activity")),
      shiny::tags$div(class = "cops-fetch-header-meta",
        shiny::tags$span(id = "cops_fetch_state", class = "cops-fetch-state", "Idle"))
    ),
    shiny::tags$div(class = "cops-fetch-progress-head",
      shiny::tags$span("Fleet progress"),
      shiny::tags$strong(id = "cops_fetch_progress_label", "0 / 0 · 0%")),
    shiny::tags$div(
      id = "cops_fetch_progress_track", class = "cops-fetch-progress-track",
      role = "progressbar", `aria-valuemin` = "0", `aria-valuemax` = "100", `aria-valuenow` = "0",
      shiny::tags$span(id = "cops_fetch_progress_bar", class = "cops-fetch-progress-bar",
        shiny::tags$span(class = "cops-fetch-progress-sheen"))
    ),
    shiny::tags$ol(class = "cops-fetch-phases", `aria-label` = "Collection stages",
      phase("prepare", 1L, "Prepare"),
      phase("nodes", 2L, "Fleet scan"),
      phase("scheduler", 3L, "Scheduler"),
      phase("merge", 4L, "Snapshot"),
      phase("complete", 5L, "Complete")),
    shiny::tags$div(class = "cops-fetch-kpis",
      kpi("complete", "Complete", "good"),
      kpi("active", "Active", "info"),
      kpi("remaining", "Remaining"),
      kpi("issues", "Issues", "warn"),
      kpi("rate", "Throughput"),
      kpi("eta", "Estimated time"),
      kpi("elapsed", "Elapsed time")),
    shiny::tags$div(class = "cops-fetch-workspace",
      shiny::tags$section(class = "cops-fetch-active",
        shiny::tags$div(class = "cops-fetch-subhead",
          shiny::tags$span("Active workers"),
          shiny::tags$span(id = "cops_fetch_active_count", class = "cops-fetch-subcount", "0")),
        shiny::tags$div(id = "cops_fetch_active_nodes", class = "cops-fetch-active-nodes",
          shiny::tags$span(class = "cops-fetch-empty", "Waiting for workers"))),
      shiny::tags$section(class = "cops-fetch-failures",
        shiny::tags$div(class = "cops-fetch-subhead",
          shiny::tags$span("Failed workers"),
          shiny::tags$span(id = "cops_fetch_failed_count",
                           class = "cops-fetch-subcount is-failed", "0")),
        shiny::tags$div(id = "cops_fetch_failed_nodes", class = "cops-fetch-failed-nodes",
          role = "status", `aria-live` = "polite",
          shiny::tags$div(class = "cops-fetch-empty", "No failed workers")))) ,
    shiny::tags$footer(class = "cops-fetch-footer",
      shiny::tags$span(id = "cops_fetch_latest", "Ready"))
  )
}
