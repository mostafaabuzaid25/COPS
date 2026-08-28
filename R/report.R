# =============================================================================
# report.R — Data Center Report entry point.
#
# The actual report data preparation lives in R/report_data.R, rendering in
# R/report_render.R, and the R Markdown template in reports/datacenter_report.Rmd.
# This file is a thin shim used by the Shiny download handler.
# =============================================================================

if (!exists("cops_sel_lookup", mode = "function")) {
  source("R/sel_library.R")
}
if (!exists("cops_report_render", mode = "function")) {
  source("R/report_render.R")
}

# -----------------------------------------------------------------------------
# File writers
# -----------------------------------------------------------------------------

cops_report_download <- function(data, file, version = "1.0.0", cache_file = NULL) {
  if (is.null(cache_file)) cache_file <- cops_report_latest_path()
  if (!cops_report_html_valid(cache_file)) {
    cache_file <- cops_report_publish_latest(data, version, cache_file)
  }
  copied <- file.copy(cache_file, file, overwrite = TRUE, copy.mode = TRUE)
  if (!isTRUE(copied) || !cops_report_html_valid(file)) {
    stop("The cached data center report could not be copied to the download")
  }
  invisible(file)
}
