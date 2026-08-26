# report_metrics.R — executive KPIs, health score, and key findings

# ---------------------------------------------------------------------------
# Executive KPIs
# ---------------------------------------------------------------------------
cops_report_kpis <- function(rp) {
  n <- max(rp$node_count, 1L)
  dt <- rp$nodes_dt

  compute <- dt[type %in% c("cpu", "gpu", "smp"), .N]
  switches <- dt[type == "SWITCH", .N]
  storage <- dt[type == "storage", .N]
  pdu <- dt[type == "pdu", .N]
  other <- n - compute - switches - storage - pdu

  online <- dt[type %in% c("cpu", "gpu", "smp", "storage") & power_state == "on", .N]
  offline <- dt[type %in% c("cpu", "gpu", "smp", "storage") & power_state != "on", .N]

  ssh_ok <- dt[, sum(ssh_reachable, na.rm = TRUE)]
  bmc_ok <- dt[, sum(bmc_reachable, na.rm = TRUE)]

  healthy <- dt[health_state %in% c("HEALTHY", "OK"), .N]
  warning <- dt[health_state %in% c("WARNING", "DEGRADED"), .N]
  critical <- dt[health_state %in% c("CRITICAL", "UNHEALTHY"), .N]
  unknown <- n - healthy - warning - critical

  list(
    total_managed = n,
    servers = compute,
    switches = switches,
    storage = storage,
    pdu = pdu,
    other = other,
    online = online,
    offline = offline,
    online_pct = round(100 * online / max(online + offline, 1), 1),
    ssh_reachable = ssh_ok,
    bmc_reachable = bmc_ok,
    ssh_reachable_pct = round(100 * ssh_ok / n, 1),
    bmc_reachable_pct = round(100 * bmc_ok / n, 1),
    healthy = healthy,
    warning = warning,
    critical = critical,
    unknown_health = unknown,
    active_sel = 0L,  # SEL events are not separately collected in current snapshot
    critical_recs = rp$recs_dt[severity == "CRITICAL", .N],
    total_recs = rp$recs_dt[, .N],
    clusters = rp$cluster_count,
    racks = rp$rack_count,
    power_on = online,
    power_off = offline
  )
}

# ---------------------------------------------------------------------------
# Health score (0-100) with documented formula
# ---------------------------------------------------------------------------
cops_report_health_score <- function(rp) {
  n <- max(rp$node_count, 1L)
  dt <- rp$nodes_dt

  # Availability: percent of compute/storage nodes reported as powered on
  compute_storage <- dt[type %in% c("cpu", "gpu", "smp", "storage"), .N]
  online <- dt[type %in% c("cpu", "gpu", "smp", "storage") & power_state == "on", .N]
  availability <- if (compute_storage > 0L) 100 * online / compute_storage else 100

  # Connectivity: average of SSH and BMC reachability over all nodes
  ssh_pct <- 100 * sum(dt$ssh_reachable, na.rm = TRUE) / n
  bmc_pct <- 100 * sum(dt$bmc_reachable, na.rm = TRUE) / n
  connectivity <- (ssh_pct + bmc_pct) / 2

  # Critical / high recommendations per 100 nodes (penalty)
  crit <- rp$recs_dt[severity == "CRITICAL", .N]
  high <- rp$recs_dt[severity == "HIGH", .N]
  rec_penalty <- min((crit * 15 + high * 5) * 100 / max(n, 100), 60)

  # Health state from BMC
  healthy <- dt[health_state %in% c("HEALTHY", "OK"), .N]
  hw_health <- if (n > 0L) 100 * healthy / n else 100

  # Telemetry coverage contribution
  coverage_pct <- mean(rp$coverage$pct, na.rm = TRUE)

  score <- (
    0.25 * availability +
    0.20 * connectivity +
    0.15 * hw_health +
    0.25 * max(0, 100 - rec_penalty) +
    0.15 * coverage_pct
  )

  score <- max(0, min(100, round(score, 1)))

  classification <- if (score >= 90) "Excellent"
                    else if (score >= 75) "Good"
                    else if (score >= 60) "Attention Required"
                    else if (score >= 40) "Degraded"
                    else "Critical"

  list(
    score = score,
    classification = classification,
    components = list(
      availability = round(availability, 1),
      connectivity = round(connectivity, 1),
      hardware_health = round(hw_health, 1),
      recommendation_health = round(max(0, 100 - rec_penalty), 1),
      data_coverage = round(coverage_pct, 1)
    ),
    formula = paste0(
      "0.25 * availability + 0.20 * connectivity + 0.15 * hardware_health + ",
      "0.25 * (100 - rec_penalty) + 0.15 * data_coverage"
    )
  )
}

# ---------------------------------------------------------------------------
# Key findings (auto-generated, not hard-coded)
# ---------------------------------------------------------------------------
cops_report_findings <- function(rp) {
  findings <- character()
  n <- max(rp$node_count, 1L)
  dt <- rp$nodes_dt
  kpi <- cops_report_kpis(rp)
  health <- cops_report_health_score(rp)

  findings <- c(findings,
    sprintf("%s of %s managed devices are currently online (%.1f%%).",
            kpi$online, kpi$online + kpi$offline, kpi$online_pct))

  ssh_missing <- dt[, .N] - dt[, sum(ssh_reachable, na.rm = TRUE)]
  bmc_missing <- dt[, .N] - dt[, sum(bmc_reachable, na.rm = TRUE)]
  findings <- c(findings,
    sprintf("%s devices are unreachable via SSH and %s via BMC.", ssh_missing, bmc_missing))

  if (kpi$critical > 0) {
    findings <- c(findings,
      sprintf("%s devices report critical health states.", kpi$critical))
  }

  if (rp$cluster_count > 0L) {
    worst_cluster <- rp$cluster_dt[order(-rec_critical, -rec_count)][1]
    findings <- c(findings,
      sprintf("Cluster '%s' has the most attention items (%s recommendations, %s critical).",
              worst_cluster$cluster, worst_cluster$rec_count, worst_cluster$rec_critical))
  }

  if (rp$rack_count > 0L) {
    worst_rack <- rp$rack_dt[order(-rec_critical, -rec_count)][1]
    findings <- c(findings,
      sprintf("Rack %s contains the largest concentration of recommendations (%s total, %s critical).",
              worst_rack$rack, worst_rack$rec_count, worst_rack$rec_critical))
  }

  low_coverage <- rp$coverage[pct < 50]
  if (nrow(low_coverage) > 0L) {
    findings <- c(findings,
      sprintf("Collection coverage is below 50%% for: %s.", paste(low_coverage$field, collapse = ", ")))
  }

  if (kpi$total_recs > 0) {
    findings <- c(findings,
      sprintf("There are %s recommendations in total, %s of which are critical.",
              kpi$total_recs, kpi$critical_recs))
  } else {
    findings <- c(findings, "No recommendations were generated from the current snapshot.")
  }

  list(findings = findings, health = health)
}
