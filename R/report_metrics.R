# report_metrics.R — report KPIs and answer-first findings

cops_report_kpis <- function(rp) {
  d <- rp$nodes_dt
  server <- d[retirement_eligible == TRUE]
  known_power <- server[power_state %in% c("on", "off")]
  list(
    total_managed = rp$node_count,
    servers = rp$server_count,
    infrastructure = rp$infrastructure_count,
    racks = rp$rack_count,
    clusters = rp$cluster_count,
    online = sum(server$power_state == "on", na.rm = TRUE),
    power_observed = nrow(known_power),
    online_pct = if (nrow(known_power)) round(100 * mean(known_power$power_state == "on"), 1) else NA_real_,
    ssh_reachable = sum(server$ssh_reachable, na.rm = TRUE),
    ssh_reachable_pct = round(100 * mean(server$ssh_reachable, na.rm = TRUE), 1),
    bmc_reachable = sum(server$bmc_reachable, na.rm = TRUE),
    bmc_reachable_pct = round(100 * mean(server$bmc_reachable, na.rm = TRUE), 1),
    cpu_cores = sum(server$cpu_cores, na.rm = TRUE),
    memory_tb = round(sum(server$memory_total_mb, na.rm = TRUE) / 1024 / 1024, 1),
    gpu_count = sum(server$gpu_count, na.rm = TRUE),
    active_jobs = sum(server$active_jobs, na.rm = TRUE),
    critical_recs = rp$recs_dt[severity == "CRITICAL", .N],
    high_recs = rp$recs_dt[severity == "HIGH", .N],
    total_recs = nrow(rp$recs_dt),
    assessed = server[!retirement_class %in% c("Insufficient Evidence", "Not Assessed"), .N],
    insufficient = server[retirement_class == "Insufficient Evidence", .N],
    retirement_review = server[retirement_class == "Retirement Review", .N],
    lifecycle_review = server[retirement_class == "Lifecycle Review", .N],
    remediate_first = server[retirement_class == "Remediate Before Lifecycle Decision", .N]
  )
}

cops_report_health_score <- function(rp) {
  d <- rp$nodes_dt[retirement_eligible == TRUE]
  availability <- if (any(d$power_state %in% c("on", "off"))) {
    100 * mean(d$power_state[d$power_state %in% c("on", "off")] == "on")
  } else NA_real_
  ssh <- 100 * mean(d$ssh_reachable)
  bmc <- 100 * mean(d$bmc_reachable)
  critical_penalty <- min(60, 100 * (15 * sum(d$rec_critical) + 5 * sum(d$rec_high)) / max(nrow(d), 100))
  coverage <- mean(rp$coverage[cohort == "Server assets"]$pct, na.rm = TRUE)
  components <- c(availability = availability, ssh = ssh, bmc = bmc,
                  recommendation_health = 100 - critical_penalty, data_coverage = coverage)
  weights <- c(availability = 0.25, ssh = 0.15, bmc = 0.15,
               recommendation_health = 0.25, data_coverage = 0.20)
  observed <- is.finite(components)
  score <- round(sum(components[observed] * weights[observed]) / sum(weights[observed]), 1)
  classification <- if (score >= 85) "Strong" else if (score >= 70) "Watch" else if (score >= 55) "Attention" else "Degraded"
  list(score = score, classification = classification,
       components = round(components, 1),
       formula = "25% observed power availability + 15% SSH reachability + 15% BMC reachability + 25% recommendation health + 20% server-data coverage",
       caveat = "Operational snapshot index; it is not a service-level objective, reliability forecast, or retirement score.")
}

cops_report_findings <- function(rp) {
  kpi <- cops_report_kpis(rp)
  health <- cops_report_health_score(rp)
  clusters <- rp$cluster_dt
  top_cluster <- if (nrow(clusters)) clusters[which.max(servers)] else NULL
  low_coverage <- rp$coverage[cohort == "Server assets" & pct < 60]
  review_total <- kpi$retirement_review + kpi$lifecycle_review + kpi$remediate_first
  statements <- c(
    sprintf("COPS manages %s assets across %s racks: %s server-class systems and %s infrastructure devices.",
            kpi$total_managed, kpi$racks, kpi$servers, kpi$infrastructure),
    sprintf("Observed server capacity totals %s CPU cores, %.1f TB RAM and %s GPUs; these are sums over records with inventory present.",
            format(kpi$cpu_cores, big.mark = ","), kpi$memory_tb, format(kpi$gpu_count, big.mark = ",")),
    sprintf("SSH reaches %s of %s servers (%.1f%%) and BMC reaches %s (%.1f%%).",
            kpi$ssh_reachable, kpi$servers, kpi$ssh_reachable_pct,
            kpi$bmc_reachable, kpi$bmc_reachable_pct),
    if (!is.null(top_cluster)) sprintf("%s is the largest assignment group with %s servers (%.1f%% of the server fleet).",
                                      top_cluster$cluster, top_cluster$servers,
                                      100 * top_cluster$servers / max(kpi$servers, 1)) else NULL,
    sprintf("The lifecycle screen assessed %s servers, flagged %s for review/remediation, and left %s as insufficient evidence.",
            kpi$assessed, review_total, kpi$insufficient),
    if (nrow(low_coverage)) sprintf("Decision-critical coverage is below 60%% for: %s.", paste(low_coverage$field, collapse = ", ")) else NULL,
    "Retirement classifications are triage signals only: purchase, warranty, maintenance-cost and longitudinal utilization records are not present in the snapshot."
  )
  list(findings = Filter(Negate(is.null), statements), health = health)
}
