# Simplified FETCH DATA progress shell. The previous streaming per-worker UI has
# been replaced with a single spinner and status line. Rendered only while a
# background collection is active; it never blocks interaction.

cops_fetch_progress_shell_ui <- function(message = "Collecting data...") {
  shiny::tags$section(
    id = "cops_fetch_stream", class = "cops-fetch-panel is-running",
    role = "region", `aria-label` = "Data collection progress",
    shiny::tags$div(
      class = "cops-fetch-spinner-shell",
      shiny::tags$span(class = "cops-ds-spinner cops-ds-spinner info", `aria-hidden` = "true"),
      shiny::tags$span(id = "cops_fetch_state", class = "cops-fetch-state", message)
    )
  )
}
