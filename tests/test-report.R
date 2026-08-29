#!/usr/bin/env Rscript

setwd(Sys.getenv("COPS_APP_DIR", "/opt/COPS"))
source("R/utils.R")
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
      node = "cpu01", rack = "R1", ru = 1, type = "CPU", cluster = "alpha",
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
      node = "gpu01", rack = "R1", ru = 3, type = "GPU", cluster = "alpha",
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
      node = "cpu_missing", rack = "R2", ru = 1, type = "CPU", cluster = "",
      power = "unknown", ssh_status = "unreachable", modes = list(),
      bmc = list(status = "missing")
    ),
    sw01 = list(
      node = "sw01", rack = "R1", ru = 40, type = "SWITCH", cluster = "",
      power = "on", ssh_status = "reachable", modes = base_modes,
      bmc = list(status = "ok", bmc_ip = "192.168.1.100", power_state = "on")
    )
  )
)

rp <- cops_report_prepare(snapshot, version = "test", generated_at = "2026-08-28T16:05:00Z")
d <- rp$nodes_dt

assert(rp$node_count == 4L, "managed-asset count is wrong")
assert(rp$server_count == 3L && rp$infrastructure_count == 1L, "server cohort is wrong")
assert(all(c("CPU", "GPU", "SWITCH") %in% d$type), "asset types must be normalized to uppercase")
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

cache_file <- tempfile(fileext = ".html")
download_file <- tempfile(fileext = ".html")
on.exit(unlink(c(cache_file, download_file), force = TRUE), add = TRUE)
writeLines(c("<!DOCTYPE html>", "<html><body>", paste(rep("cached-report", 120), collapse = " "),
             "</body></html>"), cache_file)
assert(cops_report_html_valid(cache_file), "valid cached HTML was rejected")
cops_report_download(snapshot, download_file, version = "test", cache_file = cache_file)
assert(identical(unname(tools::md5sum(cache_file)), unname(tools::md5sum(download_file))),
       "download handler did not copy the finished cached report")

app <- paste(readLines("app.R", warn = FALSE), collapse = "\n")
assert(grepl('contentType = "text/html"', app, fixed = TRUE), "report download MIME type is missing")
report_ui <- paste(readLines("R/report_ui.R", warn = FALSE), collapse = "\n")
assert(grepl('href = "reports/COPS_Data_Center_Report_Latest.html"', report_ui, fixed = TRUE),
       "data center HTML export must use the finished static report")
assert(grepl('download = "COPS_Data_Center_Report.html"', report_ui, fixed = TRUE),
       "data center HTML export must be a direct browser download")
assert(!grepl('downloadButton("export_report_btn"', report_ui, fixed = TRUE),
       "data center HTML export must not depend on a Shiny session download binding")

cat("data center report tests: OK\n")
