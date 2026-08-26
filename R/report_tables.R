# report_tables.R — interactive, captioned, wrap-capable tables for the report

library(reactable)
library(DT)
library(htmltools)

.cops_table_theme <- function() {
  # Default light theme that follows the active Quarto/Bootswatch theme.
  reactable::reactableTheme()
}

.cops_table_caption <- function(text) {
  div(class = "table-caption", text)
}

.cops_wrap_text <- function(value) {
  list(whiteSpace = "normal", wordWrap = "break-word", maxWidth = "320px")
}

.cops_make_table <- function(tbl, caption = NULL) {
  if (is.null(caption) || !nzchar(caption)) {
    tbl
  } else {
    tagList(.cops_table_caption(caption), tbl)
  }
}

cops_table_racks <- function(rack_dt, caption = NULL) {
  if (nrow(rack_dt) == 0) return(div(class = "cops-report-empty", "No rack data."))
  d <- as.data.frame(rack_dt[, .(rack, devices, compute, switch, storage, online_pct, ssh_pct, bmc_pct,
                                  rec_count, rec_critical, rec_high)])
  d$online_pct <- round(d$online_pct, 1)
  d$ssh_pct <- round(d$ssh_pct, 1)
  d$bmc_pct <- round(d$bmc_pct, 1)
  tbl <- reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 5,
            columns = list(
              rack = colDef(name = "Rack", minWidth = 60),
              devices = colDef(name = "Devices", minWidth = 70),
              compute = colDef(name = "Compute", minWidth = 70),
              switch = colDef(name = "Switches", minWidth = 70),
              storage = colDef(name = "Storage", minWidth = 70),
              online_pct = colDef(name = "Online %", format = colFormat(suffix = "%", digits = 1), minWidth = 80),
              ssh_pct = colDef(name = "SSH %", format = colFormat(suffix = "%", digits = 1), minWidth = 70),
              bmc_pct = colDef(name = "BMC %", format = colFormat(suffix = "%", digits = 1), minWidth = 70),
              rec_count = colDef(name = "Recs", minWidth = 60),
              rec_critical = colDef(name = "Critical", style = function(value) if (value > 0) list(color = "#E74C3C"), minWidth = 70),
              rec_high = colDef(name = "High", style = function(value) if (value > 0) list(color = "#E67E22"), minWidth = 60)
            ),
            theme = .cops_table_theme(),
            defaultColDef = colDef(align = "left", style = .cops_wrap_text))
  .cops_make_table(tbl, caption)
}

cops_table_clusters <- function(cluster_dt, caption = NULL) {
  if (nrow(cluster_dt) == 0) return(div(class = "cops-report-empty", "No cluster data."))
  d <- as.data.frame(cluster_dt[, .(cluster, devices, online, ssh_ok, bmc_ok, cpu_cores, memory_total_gb,
                                     gpu_count, rec_count, rec_critical)])
  tbl <- reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 5,
            columns = list(
              cluster = colDef(name = "Cluster", minWidth = 80),
              devices = colDef(name = "Devices", minWidth = 70),
              online = colDef(name = "Online", minWidth = 70),
              ssh_ok = colDef(name = "SSH", minWidth = 60),
              bmc_ok = colDef(name = "BMC", minWidth = 60),
              cpu_cores = colDef(name = "Cores", format = colFormat(digits = 0, separators = TRUE), minWidth = 80),
              memory_total_gb = colDef(name = "RAM (GB)", minWidth = 90),
              gpu_count = colDef(name = "GPUs", minWidth = 60),
              rec_count = colDef(name = "Recs", minWidth = 60),
              rec_critical = colDef(name = "Critical", style = function(value) if (value > 0) list(color = "#E74C3C"), minWidth = 70)
            ),
            theme = .cops_table_theme(),
            defaultColDef = colDef(align = "left", style = .cops_wrap_text))
  .cops_make_table(tbl, caption)
}

cops_table_inventory <- function(nodes_dt, caption = NULL) {
  d <- as.data.frame(nodes_dt[, .(hostname, rack, ru, type, cluster, power_state, health_state,
                                   ssh_reachable, bmc_reachable, manufacturer, model,
                                   cpu_cores, memory_total_mb, gpu_count, rec_count, rec_critical)])
  d$ssh_reachable <- ifelse(d$ssh_reachable, "Yes", "No")
  d$bmc_reachable <- ifelse(d$bmc_reachable, "Yes", "No")
  tbl <- reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 5,
            columns = list(
              hostname = colDef(name = "Hostname", minWidth = 120),
              rack = colDef(name = "Rack", minWidth = 60),
              ru = colDef(name = "RU", minWidth = 50),
              type = colDef(name = "Type", minWidth = 70),
              cluster = colDef(name = "Cluster", minWidth = 80),
              power_state = colDef(name = "Power", minWidth = 80),
              health_state = colDef(name = "Health", minWidth = 80),
              ssh_reachable = colDef(name = "SSH", minWidth = 60),
              bmc_reachable = colDef(name = "BMC", minWidth = 60),
              manufacturer = colDef(name = "Vendor", minWidth = 100),
              model = colDef(name = "Model", minWidth = 120),
              cpu_cores = colDef(name = "Cores", minWidth = 60),
              memory_total_mb = colDef(name = "Memory (MB)", minWidth = 90),
              gpu_count = colDef(name = "GPUs", minWidth = 60),
              rec_count = colDef(name = "Recs", minWidth = 60),
              rec_critical = colDef(name = "Critical", style = function(value) if (value > 0) list(color = "#E74C3C"), minWidth = 70)
            ),
            theme = .cops_table_theme(),
            defaultColDef = colDef(align = "left", style = .cops_wrap_text))
  .cops_make_table(tbl, caption)
}

cops_table_recommendations <- function(recs_dt, caption = NULL) {
  if (nrow(recs_dt) == 0) return(div(class = "cops-report-empty", "No recommendations."))
  d <- as.data.frame(recs_dt[, .(severity, category, hostname, finding, evidence, recommendation)])
  d$severity <- as.character(d$severity)
  tbl <- reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 5,
            columns = list(
              severity = colDef(name = "Severity", minWidth = 80,
                                style = function(value) list(color = switch(value,
                                                                            CRITICAL = "#E74C3C",
                                                                            HIGH = "#E67E22",
                                                                            MEDIUM = "#F1C40F",
                                                                            LOW = "#3498DB",
                                                                            INFORMATIONAL = "#7F8C8D",
                                                                            "#EAEAEA"))),
              category = colDef(name = "Category", minWidth = 100),
              hostname = colDef(name = "Hostname", minWidth = 120),
              finding = colDef(name = "Finding", minWidth = 160, style = .cops_wrap_text),
              evidence = colDef(name = "Evidence", minWidth = 200, style = .cops_wrap_text),
              recommendation = colDef(name = "Recommendation", minWidth = 240, style = .cops_wrap_text)
            ),
            theme = .cops_table_theme(),
            defaultColDef = colDef(align = "left", style = .cops_wrap_text))
  .cops_make_table(tbl, caption)
}

cops_table_coverage <- function(coverage, caption = NULL) {
  d <- as.data.frame(coverage[, .(field, total, present, pct)])
  tbl <- reactable(d, searchable = TRUE, sortable = TRUE, pagination = TRUE, defaultPageSize = 5,
            columns = list(
              field = colDef(name = "Field", minWidth = 140),
              total = colDef(name = "Total", minWidth = 70),
              present = colDef(name = "Present", minWidth = 70),
              pct = colDef(name = "Coverage %", format = colFormat(suffix = "%", digits = 1), minWidth = 90)
            ),
            theme = .cops_table_theme(),
            defaultColDef = colDef(align = "left", style = .cops_wrap_text))
  .cops_make_table(tbl, caption)
}

cops_table_lifecycle_summary <- function(nodes_dt, caption = NULL) {
  if (nrow(nodes_dt) == 0) return(div(class = "cops-report-empty", "No lifecycle data."))
  d <- as.data.frame(table(nodes_dt$retirement_class), stringsAsFactors = FALSE)
  names(d) <- c("Class", "Nodes")
  d <- d[order(-d$Nodes), ]
  .cops_make_table(reactable(d, sortable = TRUE, pagination = FALSE), caption)
}

cops_table_lifecycle_nodes <- function(nodes_dt, caption = NULL) {
  if (nrow(nodes_dt) == 0) return(div(class = "cops-report-empty", "No nodes."))
  cols <- c("hostname", "cluster", "rack", "type", "cpu_model", "gpu_models",
            "evaluation_score", "retirement_class", "retirement_confidence",
            "primary_review_category", "compute_per_watt")
  cols <- cols[cols %in% names(nodes_dt)]
  d <- as.data.frame(nodes_dt[, ..cols])
  tbl <- reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 5,
            columns = list(
              evaluation_score = colDef(name = "Score", minWidth = 80),
              retirement_class = colDef(name = "Class", minWidth = 120),
              retirement_confidence = colDef(name = "Confidence", minWidth = 90),
              primary_review_category = colDef(name = "Primary Review", minWidth = 140)
            ),
            defaultColDef = colDef(align = "left", style = .cops_wrap_text))
  .cops_make_table(tbl, caption)
}
