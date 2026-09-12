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
  d <- nodes_dt[, .(Hostname = hostname, Rack = rack, RU = ru, Profile = profile,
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

cops_table_interval <- function(values, digits = 1) {
  values <- suppressWarnings(as.numeric(values))
  values <- values[is.finite(values)]
  if (!length(values)) return("—")
  q <- stats::quantile(values, c(0.25, 0.5, 0.75), na.rm = TRUE, names = FALSE)
  format_value <- function(value) format(round(value, digits), nsmall = digits,
                                          big.mark = ",", trim = TRUE, scientific = FALSE)
  sprintf("%s [%s–%s]", format_value(q[2L]), format_value(q[1L]), format_value(q[3L]))
}

#' Recommendation roll-up for the management report. Exact host evidence
#' remains in the operational findings view rather than being repeated here.
cops_table_recommendation_summary <- function(recs_dt, caption = NULL) {
  if (!nrow(recs_dt)) return(cops_table_html(data.table(), caption))
  first_text <- function(values, default = "—") {
    values <- trimws(as.character(values))
    values <- values[!is.na(values) & nzchar(values)]
    if (length(values)) values[1L] else default
  }
  d <- copy(as.data.table(recs_dt))
  d[, Severity := toupper(as.character(severity))]
  d[, Category := fifelse(is.na(category) | !nzchar(trimws(category)), "Uncategorized", trimws(category))]
  d[, Hostname := fifelse(is.na(hostname), "", trimws(hostname))]
  total <- nrow(d)
  summary <- d[, .(
    Findings = .N,
    `Affected assets` = uniqueN(Hostname[nzchar(Hostname)]),
    `Share %` = round(100 * .N / total, 1),
    `Representative finding` = first_text(finding),
    `Recommended action` = first_text(recommendation)
  ), by = .(Severity, Category)]
  summary[, severity_rank := match(Severity, c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL"))]
  setorder(summary, severity_rank, -Findings, Category)
  summary[, severity_rank := NULL]
  cops_table_html(summary, caption)
}

#' Hardware cohort roll-up replacing the complete managed inventory register.
cops_table_hardware_summary <- function(nodes_dt, caption = NULL) {
  if (!nrow(nodes_dt)) return(cops_table_html(data.table(), caption))
  d <- nodes_dt[, .(
    Assets = .N,
    `Server assets` = sum(retirement_eligible %in% TRUE),
    Footprint = sprintf("%d racks · %d groups",
                        uniqueN(rack[!is.na(rack) & nzchar(rack)]),
                        uniqueN(cluster[!is.na(cluster) & nzchar(cluster)])),
    `Power on / SSH %` = sprintf("%.1f / %.1f",
      100 * mean(power_state == "on", na.rm = TRUE),
      100 * mean(ssh_reachable %in% TRUE, na.rm = TRUE)),
    `Observed capacity` = sprintf("%s cores · %.1f TB · %s GPUs",
      format(sum(cpu_cores, na.rm = TRUE), big.mark = ",", scientific = FALSE),
      sum(memory_total_mb, na.rm = TRUE) / 1024^2,
      format(sum(gpu_count, na.rm = TRUE), big.mark = ",", scientific = FALSE)),
    `Cores per asset, median [Q1–Q3]` = cops_table_interval(cpu_cores, 0),
    `Memory GB per asset, median [Q1–Q3]` = cops_table_interval(memory_total_mb / 1024, 0)
  ), by = .(`Hardware profile` = profile)]
  cops_table_html(d[order(-Assets, `Hardware profile`)], caption)
}

#' Distribution of rack-level totals. This retains the spread and outliers
#' without printing one row for every rack.
cops_table_rack_distribution <- function(rack_dt, caption = NULL) {
  if (!nrow(rack_dt)) return(cops_table_html(data.table(), caption))
  add_metric <- function(label, values, aggregate_value, suffix = "") {
    values <- suppressWarnings(as.numeric(values))
    observed <- values[is.finite(values)]
    q <- if (length(observed)) stats::quantile(observed, c(0, .25, .5, .75, 1), names = FALSE) else rep(NA_real_, 5)
    data.table(
      Metric = label,
      Racks = length(observed),
      `Fleet total / weighted rate` = if (is.finite(aggregate_value)) paste0(round(aggregate_value, 1), suffix) else "—",
      Minimum = q[1L], Q1 = q[2L], Median = q[3L], Q3 = q[4L], Maximum = q[5L]
    )
  }
  weighted_rate <- function(numerator, denominator) {
    denom <- sum(denominator, na.rm = TRUE)
    if (denom > 0) 100 * sum(numerator, na.rm = TRUE) / denom else NA_real_
  }
  summary <- rbindlist(list(
    add_metric("Managed assets per rack", rack_dt$devices, sum(rack_dt$devices, na.rm = TRUE)),
    add_metric("Server assets per rack", rack_dt$servers, sum(rack_dt$servers, na.rm = TRUE)),
    add_metric("CPU cores per rack", rack_dt$cpu_cores, sum(rack_dt$cpu_cores, na.rm = TRUE)),
    add_metric("Memory GB per rack", rack_dt$memory_total_gb, sum(rack_dt$memory_total_gb, na.rm = TRUE)),
    add_metric("GPUs per rack", rack_dt$gpu_count, sum(rack_dt$gpu_count, na.rm = TRUE)),
    add_metric("Findings per rack", rack_dt$rec_count, sum(rack_dt$rec_count, na.rm = TRUE)),
    add_metric("Power on rate", rack_dt$online_pct,
               weighted_rate(rack_dt$online, rack_dt$devices), "%"),
    add_metric("SSH reachability", rack_dt$ssh_pct,
               weighted_rate(rack_dt$ssh_ok, rack_dt$devices), "%"),
    add_metric("BMC reachability", rack_dt$bmc_pct,
               weighted_rate(rack_dt$bmc_ok, rack_dt$devices), "%")
  ), fill = TRUE)
  cops_table_html(summary, caption)
}

#' Lifecycle outcome intervals replacing the complete per-node screen register.
cops_table_lifecycle_intervals <- function(nodes_dt, caption = NULL) {
  d <- nodes_dt[retirement_eligible %in% TRUE]
  if (!nrow(d)) return(cops_table_html(data.table(), caption))
  total <- nrow(d)
  summary <- d[, .(
    `Server assets` = .N,
    `Cohort share %` = round(100 * .N / total, 1),
    `Retention score, median [Q1–Q3]` = cops_table_interval(evaluation_score, 1),
    `Evidence coverage, median [Q1–Q3]` = cops_table_interval(100 * evidence_completeness, 0),
    `Allocation %, median [Q1–Q3]` = cops_table_interval(allocation_pct, 1),
    `Dominant confidence` = {
      values <- retirement_confidence[!is.na(retirement_confidence) & nzchar(retirement_confidence)]
      if (length(values)) names(sort(table(values), decreasing = TRUE))[1L] else "—"
    }
  ), by = .(`Lifecycle outcome` = retirement_class)]
  rank <- match(summary[["Lifecycle outcome"]], c(
    "Retirement Review", "Lifecycle Review", "Remediate Before Lifecycle Decision",
    "Insufficient Evidence", "Retain / Monitor", "Retain"
  ))
  cops_table_html(summary[order(rank, -`Server assets`)], caption)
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
    Hostname = hostname, `Assignment group` = cluster, Rack = rack, Profile = profile,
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
    Hostname = hostname, `Assignment group` = cluster, Rack = rack, Profile = profile, Model = model,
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
