# report_tables.R — interactive tables for the Data Center Report

library(reactable)
library(DT)
library(htmltools)

.ksl_table_theme <- function() {
  reactable::reactableTheme(
    backgroundColor = "#1E2125",
    borderColor = "#3A3F44",
    borderWidth = "1px",
    highlightColor = "#2C3136",
    color = "#EAEAEA",
    pageButtonHoverStyle = list(backgroundColor = "#3A3F44"),
    pageButtonActiveStyle = list(backgroundColor = "#3A3F44")
  )
}

ksl_table_racks <- function(rack_dt) {
  if (nrow(rack_dt) == 0) return(div(class = "ksl-report-empty", "No rack data."))
  d <- as.data.frame(rack_dt[, .(rack, devices, compute, switch, storage, online_pct, ssh_pct, bmc_pct,
                                  rec_count, rec_critical, rec_high)])
  d$online_pct <- round(d$online_pct, 1)
  d$ssh_pct <- round(d$ssh_pct, 1)
  d$bmc_pct <- round(d$bmc_pct, 1)
  reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 10,
            columns = list(
              rack = colDef(name = "Rack"),
              devices = colDef(name = "Devices"),
              compute = colDef(name = "Compute"),
              switch = colDef(name = "Switches"),
              storage = colDef(name = "Storage"),
              online_pct = colDef(name = "Online %", format = colFormat(suffix = "%", digits = 1)),
              ssh_pct = colDef(name = "SSH %", format = colFormat(suffix = "%", digits = 1)),
              bmc_pct = colDef(name = "BMC %", format = colFormat(suffix = "%", digits = 1)),
              rec_count = colDef(name = "Recs"),
              rec_critical = colDef(name = "Critical", style = function(value) if (value > 0) list(color = "#E74C3C")),
              rec_high = colDef(name = "High", style = function(value) if (value > 0) list(color = "#E67E22"))
            ),
            theme = .ksl_table_theme(),
            defaultColDef = colDef(align = "left"))
}

ksl_table_clusters <- function(cluster_dt) {
  if (nrow(cluster_dt) == 0) return(div(class = "ksl-report-empty", "No cluster data."))
  d <- as.data.frame(cluster_dt[, .(cluster, devices, online, ssh_ok, bmc_ok, cpu_cores, memory_total_gb,
                                     gpu_count, rec_count, rec_critical)])
  reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 10,
            columns = list(
              cluster = colDef(name = "Cluster"),
              devices = colDef(name = "Devices"),
              online = colDef(name = "Online"),
              ssh_ok = colDef(name = "SSH"),
              bmc_ok = colDef(name = "BMC"),
              cpu_cores = colDef(name = "Cores", format = colFormat(digits = 0, separators = TRUE)),
              memory_total_gb = colDef(name = "RAM (GB)"),
              gpu_count = colDef(name = "GPUs"),
              rec_count = colDef(name = "Recs"),
              rec_critical = colDef(name = "Critical", style = function(value) if (value > 0) list(color = "#E74C3C"))
            ),
            theme = .ksl_table_theme(),
            defaultColDef = colDef(align = "left"))
}

ksl_table_inventory <- function(nodes_dt) {
  d <- as.data.frame(nodes_dt[, .(hostname, rack, ru, type, cluster, power_state, health_state,
                                   ssh_reachable, bmc_reachable, manufacturer, model,
                                   cpu_cores, memory_total_mb, gpu_count, rec_count, rec_critical)])
  d$ssh_reachable <- ifelse(d$ssh_reachable, "Yes", "No")
  d$bmc_reachable <- ifelse(d$bmc_reachable, "Yes", "No")
  reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 25,
            columns = list(
              hostname = colDef(name = "Hostname"),
              rack = colDef(name = "Rack"),
              ru = colDef(name = "RU"),
              type = colDef(name = "Type"),
              cluster = colDef(name = "Cluster"),
              power_state = colDef(name = "Power"),
              health_state = colDef(name = "Health"),
              ssh_reachable = colDef(name = "SSH"),
              bmc_reachable = colDef(name = "BMC"),
              manufacturer = colDef(name = "Vendor"),
              model = colDef(name = "Model"),
              cpu_cores = colDef(name = "Cores"),
              memory_total_mb = colDef(name = "Memory (MB)"),
              gpu_count = colDef(name = "GPUs"),
              rec_count = colDef(name = "Recs"),
              rec_critical = colDef(name = "Critical", style = function(value) if (value > 0) list(color = "#E74C3C"))
            ),
            theme = .ksl_table_theme(),
            defaultColDef = colDef(align = "left"))
}

ksl_table_recommendations <- function(recs_dt) {
  if (nrow(recs_dt) == 0) return(div(class = "ksl-report-empty", "No recommendations."))
  d <- as.data.frame(recs_dt[, .(severity, category, hostname, finding, evidence, recommendation)])
  d$severity <- as.character(d$severity)
  reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 25,
            columns = list(
              severity = colDef(name = "Severity",
                                style = function(value) list(color = switch(value,
                                                                            CRITICAL = "#E74C3C",
                                                                            HIGH = "#E67E22",
                                                                            MEDIUM = "#F1C40F",
                                                                            LOW = "#3498DB",
                                                                            INFORMATIONAL = "#7F8C8D",
                                                                            "#EAEAEA"))),
              category = colDef(name = "Category"),
              hostname = colDef(name = "Hostname"),
              finding = colDef(name = "Finding"),
              evidence = colDef(name = "Evidence"),
              recommendation = colDef(name = "Recommendation")
            ),
            theme = .ksl_table_theme(),
            defaultColDef = colDef(align = "left"))
}

ksl_table_coverage <- function(coverage) {
  d <- as.data.frame(coverage[, .(field, total, present, pct)])
  reactable(d, searchable = TRUE, sortable = TRUE, pagination = TRUE, defaultPageSize = 25,
            columns = list(
              field = colDef(name = "Field"),
              total = colDef(name = "Total"),
              present = colDef(name = "Present"),
              pct = colDef(name = "Coverage %", format = colFormat(suffix = "%", digits = 1))
            ),
            theme = .ksl_table_theme(),
            defaultColDef = colDef(align = "left"))
}
