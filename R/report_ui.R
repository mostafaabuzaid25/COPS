# report_ui.R — Shiny UI helper for the Data Center Report export.

#' Highly-visible Data Center Report download button.
cops_report_button <- function() {
  downloadButton("export_report_btn",
                 "Export Data Center Report",
                 class = "btn btn-sm btn-primary",
                 icon = shiny::icon("file-export"))
}
