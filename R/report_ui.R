# report_ui.R — Shiny UI helper for the Data Center Report export.

#' Highly-visible Data Center Report action group.
cops_report_button <- function() {
  div(class = "cops-report-actions", style = "display: inline-flex; gap: 6px; align-items: center;",
    downloadButton("export_report_btn",
                   "Export Data Center Report",
                   class = "btn btn-sm btn-primary",
                   icon = shiny::icon("file-export")),
    downloadButton("export_report_pdf_btn",
                   "PDF",
                   class = "btn btn-sm btn-default"),
    tags$a(href = "reports/COPS_Data_Center_Report_Latest.html",
           target = "_blank",
           class = "btn btn-sm btn-default",
           "Open HTML"),
    tags$a(href = "reports/COPS_Data_Center_Report_Latest.pdf",
           target = "_blank",
           class = "btn btn-sm btn-default",
           "Open PDF")
  )
}
