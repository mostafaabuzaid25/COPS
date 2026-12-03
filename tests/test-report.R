#!/usr/bin/env Rscript

setwd(Sys.getenv("COPS_APP_DIR", "/opt/COPS"))
source("R/utils.R")
source("R/profile_registry.R")
source("R/recommendations.R")
source("R/report_lifecycle.R")
source("R/report_analytics.R")
source("R/report_data.R")
source("R/report_metrics.R")
source("R/report_plots.R")
source("R/report_tables.R")
source("R/report_render.R")
source("R/report.R")

assert <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)

base_modes <- list(health = list(label = "HEALTHY"))
snapshot <- list(
  meta = list(generated_at = "2026-08-28T16:00:00Z"),
  nodes = list(
    cpu01 = list(
      node = "cpu01", rack = "R1", ru = 1, profile = "cpu", cluster = "alpha",
      power = "on", ssh_status = "reachable", modes = base_modes,
      hardware = list(cpu_cores = 64, memory_mb = list(total = 524288), manufacturer = "Dell",
                      model = "PowerEdge R760", serial = "CPU001", kernel = "5.14.0"),
      inventory = list(
        system = list(manufacturer = "Dell", product_name = "PowerEdge R760", serial = "CPU001",
                      bios_version = "1.2.3", bios_release_date = "01/15/2025"),
        processors = list(list(model = "Xeon Gold", physical_cores = 32, threads = 32),
                          list(model = "Xeon Gold", physical_cores = 32, threads = 32))
      ),
      os = list(name = "rhel", version = "9.6", cpu_pct = list(value = 45),
                memory_pct = list(value = 52), memory_total_mb = list(value = 524288)),
      slurm = list(state = "ALLOCATED", cpu_allocated = 32, cpu_total = 64, active_jobs = 2),
      bmc = list(status = "ok", bmc_ip = "192.168.1.10", power_state = "on",
                 power_w = list(value = 420), cpu_temp_max_c = list(value = 62),
                 inlet_temp_c = list(value = 21))
    ),
    gpu01 = list(
      node = "gpu01", rack = "R1", ru = 3, profile = "gpu", cluster = "alpha",
      power = "on", ssh_status = "reachable", modes = base_modes,
      hardware = list(cpu_cores = 48, memory_mb = list(total = 262144), manufacturer = "Dell",
                      model = "PowerEdge R760xa", serial = "GPU001", kernel = "5.14.0"),
      inventory = list(
        system = list(manufacturer = "Dell", product_name = "PowerEdge R760xa", serial = "GPU001",
                      bios_version = "2.0.0", bios_release_date = "11/23/2023"),
        processors = list(list(model = "Xeon Gold 5418Y", physical_cores = 24, threads = 24),
                          list(model = "Xeon Gold 5418Y", physical_cores = 24, threads = 24))
      ),
      gpu = list(count = 4, model = "NVIDIA L40S", utilization_pct = 35, power_total_w = 510,
                 devices = list(list(name = "NVIDIA L40S", utilization_pct = 35, power_w = 127.5))),
      os = list(name = "rhel", version = "8.10", cpu_pct = list(value = 20),
                memory_pct = list(value = 30), memory_total_mb = list(value = 262144)),
      slurm = list(state = "MIXED", cpu_allocated = 24, cpu_total = 48,
                   gpu_allocated = 2, gpu_total = 4, active_jobs = 1),
      bmc = list(status = "ok", bmc_ip = "192.168.1.11", power_state = "on",
                 power_w = list(value = 740), cpu_temp_max_c = list(value = 67),
                 inlet_temp_c = list(value = 22))
    ),
    cpu_missing = list(
      node = "cpu_missing", rack = "R2", ru = 1, profile = "cpu", cluster = "",
      power = "unknown", ssh_status = "unreachable", modes = list(),
      bmc = list(status = "missing")
    ),
    sw01 = list(
      node = "sw01", rack = "R1", ru = 40, profile = "network", cluster = "",
      power = "on", ssh_status = "reachable", modes = base_modes,
      bmc = list(status = "ok", bmc_ip = "192.168.1.100", power_state = "on")
    )
  )
)

rp <- cops_report_prepare(snapshot, version = "test", generated_at = "2026-08-28T16:05:00Z")
d <- rp$nodes_dt

assert(rp$node_count == 4L, "managed-asset count is wrong")
assert(rp$server_count == 3L && rp$infrastructure_count == 1L, "server cohort is wrong")
assert(all(c("CPU", "GPU", "NETWORK") %in% d$profile), "asset profiles must be normalized to uppercase")
assert(d[hostname == "cpu01"]$cpu_model == "Xeon Gold", "processor model extraction is wrong")
assert(d[hostname == "cpu01"]$cpu_cores == 64, "CPU core extraction is wrong")
assert(d[hostname == "cpu01"]$memory_total_mb == 524288, "memory extraction is wrong")
assert(d[hostname == "gpu01"]$gpu_count == 4, "GPU count extraction is wrong")
assert(grepl("L40S", d[hostname == "gpu01"]$gpu_models), "GPU model extraction is wrong")
assert(d[hostname == "gpu01"]$slurm_gpu_alloc_pct == 50, "GPU allocation extraction is wrong")
assert(d[hostname == "sw01"]$retirement_class == "Not Assessed", "infrastructure entered lifecycle model")
assert(d[hostname == "cpu_missing"]$retirement_class == "Insufficient Evidence", "missing data became a retirement result")
assert(!any(grepl("\\.x$|\\.y$", names(d))), "lifecycle merge introduced duplicate-suffix columns")
assert(all(rp$coverage$total[rp$coverage$cohort == "Server assets"] == 3L), "coverage denominator is wrong")
assert(all(c("descriptive_dt", "correlation_tests", "cluster_tests", "outliers") %in% names(rp$analytics)),
       "analytical outputs are incomplete")
assert(all(d$retirement_confidence %in% c("Moderate", "Limited", "Low")), "confidence uses unsupported levels")
assert(all(d[retirement_eligible == TRUE]$decision_evidence ==
             "Snapshot-only; validate with 90-day telemetry and commercial lifecycle records"),
       "decision evidence gate is missing")

rmd <- paste(readLines("reports/datacenter_report.Rmd", warn = FALSE), collapse = "\n")
for (heading in c("# Technical summary", "# Fleet architecture and scope",
                  "# Operational cross-section", "# Server lifecycle and retirement assessment",
                  "# Data quality and collection coverage", "# Methodology",
                  "# Limitations, uncertainty and robustness", "# Recommended next steps",
                  "# Further questions")) {
  assert(grepl(heading, rmd, fixed = TRUE), paste("report is missing", heading))
}
assert(grepl("not predicted failure probability", rmd, fixed = TRUE), "predictive limitation is missing")
assert(grepl("90 days", rmd, fixed = TRUE), "retirement validation horizon is missing")
assert(grepl("cops_table_recommendation_summary", rmd, fixed = TRUE),
       "recommendation register was not replaced by a grouped summary")
assert(grepl("cops_table_hardware_summary", rmd, fixed = TRUE),
       "hardware cohort summary is missing")
assert(grepl("cops_table_rack_distribution", rmd, fixed = TRUE),
       "rack distribution intervals are missing")
assert(grepl("cops_table_lifecycle_intervals", rmd, fixed = TRUE),
       "lifecycle outcome intervals are missing")
assert(!grepl("cops_table_inventory(rp$nodes_dt", rmd, fixed = TRUE),
       "complete managed inventory must not be embedded in the summary report")
assert(!grepl("cops_table_lifecycle_nodes(rp$nodes_dt", rmd, fixed = TRUE),
       "complete lifecycle register must not be embedded in the summary report")

recommendation_summary <- as.character(cops_table_recommendation_summary(rp$recs_dt))
assert(grepl("Affected assets", recommendation_summary, fixed = TRUE),
       "recommendation summary does not report affected assets")
hardware_summary <- as.character(cops_table_hardware_summary(rp$nodes_dt))
assert(grepl("Hardware profile", hardware_summary, fixed = TRUE),
       "hardware summary is missing its cohort key")
rack_summary <- as.character(cops_table_rack_distribution(rp$rack_dt))
assert(grepl("Fleet total / weighted rate", rack_summary, fixed = TRUE),
       "rack summary is missing fleet-weighted rates")

cache_file <- tempfile(fileext = ".html")
download_file <- tempfile(fileext = ".html")
on.exit(unlink(c(cache_file, download_file), force = TRUE), add = TRUE)
writeLines(c("<!DOCTYPE html>", "<html><body>", paste(rep("cached-report", 120), collapse = " "),
             "</body></html>"), cache_file)
assert(cops_report_html_valid(cache_file), "valid cached HTML was rejected")
cops_report_download(snapshot, download_file, version = "test", cache_file = cache_file)
assert(identical(unname(tools::md5sum(cache_file)), unname(tools::md5sum(download_file))),
       "download handler did not copy the finished cached report")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
assert(!grepl('output$export_report_btn <- downloadHandler(', app, fixed = TRUE) &&
       !grepl('output$export_report_pdf_btn <- downloadHandler(', app, fixed = TRUE),
       "data-center report downloads stay retired as session-bound handlers")
report_ui <- paste(readLines("R/report_ui.R", warn = FALSE), collapse = "\n")
assert(grepl('"COPS_Data_Center_Report_Latest.html"', report_ui, fixed = TRUE),
       "Report Center must use the finished static data center report")
assert(grepl('"COPS_Data_Center_Report_Latest.pdf"', report_ui, fixed = TRUE),
       "Report Center must expose the finished data center PDF")
assert(grepl("cops_reports_page_ui", report_ui, fixed = TRUE),
       "central Report Center UI is missing")
assert(grepl('cops_action_button("regenerate_reports"', report_ui, fixed = TRUE),
       "Report Center must provide an explicit regeneration control")
assert(!grepl('downloadButton("export_report_btn"', report_ui, fixed = TRUE),
       "data center HTML export must not depend on a Shiny session download binding")
assert(!grepl("cops_report_button(),", app, fixed = TRUE),
       "report controls must not remain in the application header")
network_nav <- regexpr('tabPanel("Network Topology"', app, fixed = TRUE)[1L]
documentation_nav <- regexpr('tabPanel("Documentation"', app, fixed = TRUE)[1L]
config_nav <- regexpr('tabPanel("Config"', app, fixed = TRUE)[1L]
assert(network_nav > 0L && network_nav < documentation_nav &&
       documentation_nav < config_nav,
       "DOCUMENTATION must appear after Network Topology and before Config")
assert(regexpr('tabPanel("REPORTS"', app, fixed = TRUE)[1L] < 0L,
       "the retired REPORTS tab no longer exists in the main navigation")
assert(grepl('processx::process$new(script', app, fixed = TRUE),
       "report regeneration must run outside the Shiny event loop")
report_css <- paste(readLines("www/reports.css", warn = FALSE), collapse = "\n")
assert(grepl("font-size: 0.96rem", report_css, fixed = TRUE),
       "report highlight labels must use the larger readable font")

# BIOS date parse resilience — as.Date(tryFormats=...) still stops (not
# warns) when no format matches, and suppressWarnings cannot contain a
# stop().  Vendor release-date strings outside the format list must
# degrade to NA (Insufficient Evidence), never throw through the report
# builder.
assert(is.na(tryCatch(cops_rd_bios_date("Dec-02-2026"),
                      error = function(e) "THREW")),
       "unparseable BIOS release date threw instead of NA")
assert(is.na(tryCatch(cops_rd_bios_date("garbage"),
                      error = function(e) "THREW")),
       "garbage BIOS release date threw instead of NA")
lcs <- tryCatch(cops_lc_bios_date_score(c("1999-01-01", "garbage", NA)),
                error = function(e) "THREW")
assert(!identical(lcs, "THREW") && length(lcs) == 3L &&
       is.na(lcs[2L]) && is.na(lcs[3L]) && is.finite(lcs[1L]),
       "bios_date_score threw or lost rows on mixed input")

# The restore-date observer must not hand a bare as.Date() result to
# is.na() — as.Date(NULL) returns a length-0 Date (if(logical(0)) throws
# "argument is of length zero") and non-ISO input throws outright.
assert(!grepl("day <- suppressWarnings(as.Date(input$tm_restore_date",
              app, fixed = TRUE),
       "restore-date observer still parses input unguarded")

cat("data center report tests: OK\n")
