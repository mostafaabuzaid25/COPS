# report_ui.R — centralized report library for cached COPS reports.

# Report generation happens in the refresh pipeline. This UI intentionally
# serves immutable cached files directly, so opening or downloading a report
# never occupies the user's Shiny session.

cops_report_asset_meta <- function(filename) {
  path <- tryCatch(cops_public_report_path(filename, must_exist = FALSE),
                   error = function(error) "")
  info <- if (nzchar(path) && file.exists(path)) file.info(path) else NULL
  ready <- !is.null(info) && nrow(info) > 0L && is.finite(info$size[1L]) && info$size[1L] > 0L
  list(
    ready = ready,
    size = if (ready) as.numeric(info$size[1L]) else NA_real_,
    modified = if (ready) info$mtime[1L] else as.POSIXct(NA)
  )
}

cops_report_size_label <- function(bytes) {
  if (!is.finite(bytes)) return("Pending")
  units <- c("B", "KB", "MB", "GB")
  index <- min(floor(log(max(bytes, 1), 1024)) + 1L, length(units))
  sprintf(if (index <= 2L) "%.0f %s" else "%.1f %s",
          bytes / 1024^(index - 1L), units[index])
}

cops_report_action <- function(label, filename, download_name = NULL,
                               primary = FALSE, icon_name = "external-link-alt") {
  attributes <- list(
    href = paste0("reports/", filename),
    class = paste("btn btn-sm", if (primary) "btn-primary" else "btn-default"),
    shiny::icon(icon_name),
    paste0(" ", label)
  )
  if (is.null(download_name)) {
    attributes$target <- "_blank"
    attributes$rel <- "noopener"
  } else {
    attributes$download <- download_name
  }
  do.call(tags$a, attributes)
}

cops_report_format_status <- function(label, meta) {
  div(class = paste("cops-report-format", if (meta$ready) "is-ready" else "is-pending"),
    span(class = "cops-report-format-name", label),
    span(class = "cops-report-format-size", cops_report_size_label(meta$size))
  )
}

cops_report_card <- function(kind, eyebrow, title, description, highlights,
                             html_filename, pdf_filename) {
  html_meta <- cops_report_asset_meta(html_filename)
  pdf_meta <- cops_report_asset_meta(pdf_filename)
  newest <- suppressWarnings(max(c(html_meta$modified, pdf_meta$modified), na.rm = TRUE))
  newest_label <- if (is.finite(as.numeric(newest))) {
    format(newest, "%b %d, %Y · %I:%M %p %Z")
  } else {
    "Waiting for the first refresh cycle"
  }
  base_name <- sub("_Latest\\.(html|pdf)$", "", html_filename, ignore.case = TRUE)

  div(class = paste("cops-report-card", paste0("is-", kind)),
    div(class = "cops-report-card-header",
      div(class = "cops-report-card-icon", shiny::icon(if (kind == "network") "project-diagram" else "server")),
      div(
        div(class = "cops-report-card-eyebrow", eyebrow),
        h3(title),
        p(description)
      )
    ),
    div(class = "cops-report-highlights",
      lapply(highlights, function(item) div(shiny::icon("check"), span(item)))
    ),
    div(class = "cops-report-formats",
      cops_report_format_status("Interactive HTML", html_meta),
      cops_report_format_status("Printable PDF", pdf_meta)
    ),
    div(class = "cops-report-card-actions",
      cops_report_action("Open HTML", html_filename, primary = TRUE),
      cops_report_action("Download HTML", html_filename,
                         paste0(base_name, ".html"), icon_name = "download"),
      cops_report_action("Open PDF", pdf_filename, icon_name = "file-pdf"),
      cops_report_action("Download PDF", pdf_filename,
                         paste0(base_name, ".pdf"), icon_name = "download")
    ),
    div(class = "cops-report-updated",
      shiny::icon("clock"), span("Latest published: "), tags$strong(newest_label)
    )
  )
}

#' Report workspace body — mounted under Config → Reports (both the legacy
#' config tabset and the Administration Center "Operations & Recovery"
#' section).  The retired main-nav REPORTS tab redirects there.
cops_reports_page_ui <- function() {
  cops_config_workspace(
    "Reports",
    "Concise operational reports generated from the latest completed collection snapshot. Open them in the browser for interactive review or download a portable copy.",
    icon_name = "file-lines",
    eyebrow = "Operations & recovery",
    badges = tagList(
      cops_config_badge("Auto-published", "sync-alt", "info"),
      cops_config_badge("HTML + PDF", "file-arrow-down", "neutral")),
    actions = tagList(
      cops_action_button("regenerate_reports", "Regenerate Reports",
        icon = shiny::icon("rotate"), class = "btn btn-primary cops-report-regenerate"),
      uiOutput("reports_generation_status", inline = TRUE)),
    class = "cops-reports-page",
    div(class = "cops-reports-controls",
      div(class = "cops-reports-refresh-note",
        shiny::icon("sync-alt"),
        div(tags$strong("Automatic publishing"), span("Updated after each full collection"))
      )
    ),
    div(class = "cops-reports-grid",
      cops_report_card(
        "datacenter", "CAPACITY · HEALTH · LIFECYCLE", "Data Center Technical Assessment",
        "A management-ready view of the full hardware estate, capacity, data quality, and retirement screening.",
        c("Fleet, rack, and cluster totals", "Capacity and health distributions",
          "Evidence-aware lifecycle assessment"),
        "COPS_Data_Center_Report_Latest.html", "COPS_Data_Center_Report_Latest.pdf"
      ),
      cops_report_card(
        "network", "TOPOLOGY · ROUTING · BMC", "Network Infrastructure Report",
        "A compact view of network domains, subnet coverage, interface state, routing patterns, and BMC reachability.",
        c("Domain and subnet overview", "Interface-state and route summaries",
          "Prioritized network findings"),
        "COPS_Network_Report_Latest.html", "COPS_Network_Report_Latest.pdf"
      )
    ),
    div(class = "cops-reports-footnote",
      shiny::icon("info-circle"),
      span("Reports summarize long registers into grouped totals and intervals. Exact row-level data remains available in the operational tables and CSV/JSON exports.")
    )
  )
}
