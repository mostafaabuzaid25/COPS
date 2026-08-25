

# High-level report analytics entry point -------------------------------------

ksl_report_analytics <- function(rp) {
  if (is.null(rp) || !is.data.frame(rp$nodes_dt)) return(NULL)
  d <- as.data.table(rp$nodes_dt)

  # Descriptive stats for major metrics
  stats <- list(
    cpu_util = ksl_an_stats(d$cpu_pct),
    memory_util = ksl_an_stats(d$memory_pct),
    power = ksl_an_stats(d$power_w),
    cpu_temp = ksl_an_stats(d$cpu_temp_c),
    inlet_temp = ksl_an_stats(d$inlet_temp_c),
    evaluation_score = ksl_an_stats(d$evaluation_score),
    compute_per_watt = ksl_an_stats(d$compute_per_watt)
  )

  # Peer percentiles
  d$cpu_temp_percentile <- ksl_an_peer_percentile(d$cpu_temp_c, d$type)
  d$power_percentile <- ksl_an_peer_percentile(d$power_w, d$type)
  d$compute_per_watt_percentile <- ksl_an_peer_percentile(d$compute_per_watt, d$type)
  d$reliability_percentile <- ksl_an_peer_percentile(d$reliability_score, d$type)

  # Pareto analyses
  pareto <- list(
    power_by_node = ksl_an_pareto(d, "hostname", "power_w"),
    errors_by_node = ksl_an_pareto(d, "hostname", "journal_errors_24h"),
    compute_by_node = ksl_an_pareto(d, "hostname", "total_compute_gflops")
  )

  # Outliers
  outliers <- list(
    power = ksl_an_outliers(d, "power_w", "cluster"),
    cpu_temp = ksl_an_outliers(d, "cpu_temp_c", "cluster"),
    cpu_util = ksl_an_outliers(d, "cpu_pct", "cluster")
  )

  # Correlations
  corr <- ksl_an_correlation(d[, .(cpu_pct, memory_pct, power_w, cpu_temp_c,
                                   inlet_temp_c, age_score, evaluation_score,
                                   reliability_score, compute_per_watt)])

  list(
    nodes_dt = d,
    stats = stats,
    pareto = pareto,
    outliers = outliers,
    correlation = corr
  )
}
