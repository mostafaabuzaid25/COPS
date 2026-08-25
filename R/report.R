# =============================================================================
# report.R — Data Center Report entry point.
#
# The actual report data preparation lives in R/report_data.R, rendering in
# R/report_render.R, and the Quarto template in reports/datacenter_report.qmd.
# This file is now a thin shim that delegates to the Quarto-based renderer.
# =============================================================================

if (!exists("ksl_sel_lookup", mode = "function")) {
  source("R/sel_library.R")
}
if (!exists("ksl_report_render", mode = "function")) {
  source("R/report_render.R")
}

# -----------------------------------------------------------------------------
# File writers
# -----------------------------------------------------------------------------

ksl_report_download <- function(data, file, version = "1.0.0") {
  ksl_report_render(data, file, version)
}
