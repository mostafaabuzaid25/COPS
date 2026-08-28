# report_tables.R — compact, printable HTML tables

library(data.table)
library(htmltools)
library(knitr)

cops_table_html <- function(data, caption = NULL, digits = 1, max_rows = Inf) {
  d <- as.data.frame(data, stringsAsFactors = FALSE)
  note <- NULL
  if (is.finite(max_rows) && nrow(d) > max_rows) {
    note <- sprintf("Showing %s of %s rows; the complete row set remains in the source snapshot.", max_rows, nrow(d))
    d <- head(d, max_rows)
  }
  if (!nrow(d)) return(div(class = "report-empty", "No observed records for this table."))
  numeric_columns <- vapply(d, is.numeric, logical(1))
  d[numeric_columns] <- lapply(d[numeric_columns], function(x) round(x, digits))
  d[] <- lapply(d, function(x) {
    value <- as.character(x)
    value[is.na(value) | value %in% c("NA", "NaN", "Inf", "-Inf")] <- "—"
    value
  })
  tagList(
    if (!is.null(caption)) div(class = "table-caption", caption),
    div(class = "report-table-wrap", HTML(knitr::kable(d, format = "html", escape = TRUE,
                                                        table.attr = "class='table table-sm report-table'"))),
    if (!is.null(note)) div(class = "table-note", note)
  )
}

cops_table_racks <- function(rack_dt, caption = NULL) {
  d <- rack_dt[, .(Rack = rack, Assets = devices, Servers = servers, Infrastructure = infrastructure,
                   `Power on %` = online_pct, `SSH %` = ssh_pct, `BMC %` = bmc_pct,
                   `CPU cores` = cpu_cores, `Memory GB` = memory_total_gb, GPUs = gpu_count,
                   Findings = rec_count)]
  cops_table_html(d[order(-Servers)], caption)
}

cops_table_clusters <- function(cluster_dt, caption = NULL) {
  d <- cluster_dt[, .(`Assignment group` = cluster, Servers = servers, Online = online,
                      `Power on %` = online_pct, `SSH %` = ssh_pct, `BMC %` = bmc_pct,
                      `CPU cores` = cpu_cores, `Memory GB` = memory_total_gb, GPUs = gpu_count,
                      `Active jobs` = active_jobs, Findings = rec_count)]
  cops_table_html(d[order(-Servers)], caption)
}

cops_table_inventory <- function(nodes_dt, caption = NULL, max_rows = Inf) {
  d <- nodes_dt[, .(Hostname = hostname, Rack = rack, RU = ru, Type = type,
                    `Assignment group` = cluster, Power = power_state, SSH = ssh_status, BMC = bmc_status,
                    Vendor = manufacturer, Model = model, Serial = serial, `CPU model` = cpu_model,
                    Cores = cpu_cores, `Memory GB` = memory_total_mb / 1024, GPUs = gpu_count,
                    OS = fifelse(!is.na(os_name), paste(os_name, os_version), NA_character_),
                    `Lifecycle screen` = retirement_class)]
  cops_table_html(d[order(`Assignment group`, Hostname)], caption, max_rows = max_rows)
}

cops_table_recommendations <- function(recs_dt, caption = NULL, max_rows = 100L) {
  if (!nrow(recs_dt)) return(cops_table_html(data.table(), caption))
  d <- recs_dt[, .(Severity = as.character(severity), Category = category, Hostname = hostname,
                   Finding = finding, Evidence = evidence, Recommendation = recommendation)]
  order_levels <- match(d$Severity, c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL"))
  cops_table_html(d[order(order_levels)], caption, max_rows = max_rows)
}

cops_table_coverage <- function(coverage, caption = NULL) {
  d <- coverage[, .(Field = field, Cohort = cohort, Present = present, Total = total,
                    Missing = missing, `Coverage %` = pct)]
  cops_table_html(d[order(`Coverage %`)], caption)
}

cops_table_lifecycle_summary <- function(nodes_dt, caption = NULL) {
  d <- nodes_dt[retirement_eligible == TRUE, .N, by = retirement_class][order(-N)]
  setnames(d, c("retirement_class", "N"), c("Classification", "Server assets"))
  cops_table_html(d, caption)
}

cops_table_lifecycle_nodes <- function(nodes_dt, caption = NULL, max_rows = 100L) {
  d <- nodes_dt[retirement_eligible == TRUE, .(
    Hostname = hostname, `Assignment group` = cluster, Rack = rack, Type = type,
    Model = model, `CPU model` = cpu_model, GPUs = gpu_count,
    Score = evaluation_score, `Score range` = ifelse(is.finite(score_low), sprintf("%.1f–%.1f", score_low, score_high), "—"),
    Screen = retirement_class, Confidence = retirement_confidence,
    Sensitivity = sensitivity_label, Evidence = lifecycle_reason
  )]
  rank <- match(d$Screen, c("Retirement Review", "Remediate Before Lifecycle Decision", "Lifecycle Review",
                           "Retain / Monitor", "Retain", "Insufficient Evidence"))
  cops_table_html(d[order(rank, Score)], caption, max_rows = max_rows)
}

cops_table_lifecycle_candidates <- function(nodes_dt, caption = NULL, max_rows = 50L) {
  classes <- c("Retirement Review", "Remediate Before Lifecycle Decision", "Lifecycle Review")
  d <- nodes_dt[retirement_eligible == TRUE & retirement_class %in% classes, .(
    Hostname = hostname, `Assignment group` = cluster, Rack = rack, Type = type, Model = model,
    Score = evaluation_score, `Score range` = sprintf("%.1f–%.1f", score_low, score_high),
    Screen = retirement_class, Confidence = retirement_confidence,
    `Observed allocation %` = allocation_pct, `Observed power W` = power_w,
    Rationale = lifecycle_reason
  )]
  cops_table_html(d[order(Score)], caption, max_rows = max_rows)
}

cops_table_descriptive <- function(descriptive_dt, caption = NULL) {
  d <- descriptive_dt[, .(Metric = metric, Observed = n, Missing = missing, `Coverage %` = coverage_pct,
                          Mean = mean, SD = sd, Median = median, Q1 = q1, Q3 = q3,
                          `Median interval` = ifelse(is.finite(median_ci_low),
                            sprintf("%.1f–%.1f", median_ci_low, median_ci_high), "—"))]
  cops_table_html(d, caption)
}

cops_table_inference <- function(analytics, caption = NULL) {
  format_p <- function(value) {
    ifelse(!is.finite(value), "—", ifelse(value < 0.0001, "<0.0001", sprintf("%.4f", value)))
  }
  cluster <- analytics$cluster_tests[, .(
    Analysis = "Cluster distribution comparison", Comparison = metric, N = n,
    Estimate = ifelse(is.finite(effect_size), sprintf("effect %.3f (%s)", effect_size, effect_label), "—"),
    `Adjusted p` = format_p(adjusted_p)
  )]
  correlation <- analytics$correlation_tests[, .(
    Analysis = "Spearman association", Comparison = comparison, N = n,
    Estimate = ifelse(is.finite(rho), sprintf("rho %.3f (%s)", rho, interpretation), "—"),
    `Adjusted p` = format_p(adjusted_p)
  )]
  cops_table_html(rbindlist(list(cluster, correlation), fill = TRUE), caption, digits = 4)
}

cops_table_quality <- function(quality, caption = NULL) {
  d <- quality$findings[, .(Severity = severity, Check = check, Evidence = evidence,
                           Impact = impact, Remediation = remediation)]
  cops_table_html(d, caption)
}
