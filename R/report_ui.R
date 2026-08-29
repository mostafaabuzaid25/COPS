# report_ui.R — Shiny UI helper for the Data Center Report export.

#' Highly-visible Data Center Report action group.
cops_report_button <- function() {
  div(class = "cops-report-actions", style = "display: inline-flex; gap: 6px; align-items: center;",
    tags$a(id = "export_report_link",
           href = "reports/COPS_Data_Center_Report_Latest.html",
           download = "COPS_Data_Center_Report.html",
           class = "btn btn-sm btn-primary",
           shiny::icon("file-export"),
           " Export Data Center Report"),
    tags$a(id = "export_report_pdf_link",
           href = "reports/COPS_Data_Center_Report_Latest.pdf",
           download = "COPS_Data_Center_Report.pdf",
           class = "btn btn-sm btn-default",
           shiny::icon("download"),
           " PDF"),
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
