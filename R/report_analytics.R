# report_analytics.R — cross-sectional descriptive and exploratory statistics

library(data.table)

cops_an_numeric <- function(x) {
  value <- suppressWarnings(as.numeric(x))
  value[!is.finite(value)] <- NA_real_
  value
}

cops_an_summary <- function(x) {
  x <- cops_an_numeric(x)
  observed <- x[is.finite(x)]
  if (!length(observed)) {
    return(list(n = 0L, missing = length(x), mean = NA_real_, sd = NA_real_, median = NA_real_,
                q1 = NA_real_, q3 = NA_real_, p5 = NA_real_, p95 = NA_real_, min = NA_real_, max = NA_real_))
  }
  quantiles <- quantile(observed, c(0.05, 0.25, 0.50, 0.75, 0.95), names = FALSE, type = 7)
  list(n = length(observed), missing = length(x) - length(observed), mean = mean(observed),
       sd = if (length(observed) > 1L) sd(observed) else NA_real_, median = quantiles[3],
       q1 = quantiles[2], q3 = quantiles[4], p5 = quantiles[1], p95 = quantiles[5],
       min = min(observed), max = max(observed))
}

cops_an_bootstrap_median <- function(x, repetitions = 500L, seed = 1729L) {
  values <- cops_an_numeric(x)
  values <- values[is.finite(values)]
  if (length(values) < 8L || length(unique(values)) < 2L) return(c(NA_real_, NA_real_))
  set.seed(seed)
  estimates <- replicate(repetitions, median(sample(values, length(values), replace = TRUE)))
  as.numeric(quantile(estimates, c(0.025, 0.975), names = FALSE, type = 7))
}

cops_an_peer_percentile <- function(x, cohort) {
  x <- cops_an_numeric(x)
  cohort <- as.character(cohort)
  out <- rep(NA_real_, length(x))
  for (group in unique(cohort)) {
    idx <- which(cohort == group & is.finite(x))
    if (!length(idx)) next
    out[idx] <- if (length(unique(x[idx])) == 1L) 50 else 100 * rank(x[idx], ties.method = "average") / length(idx)
  }
  round(out, 1)
}

cops_an_outliers <- function(d, metric, cohort = "cluster") {
  if (!(metric %in% names(d))) return(data.table())
  result <- as.data.table(copy(d))[, .(hostname, cluster, profile, value = cops_an_numeric(get(metric)))]
  result[, group := if (cohort %in% names(d)) as.character(d[[cohort]]) else "All"]
  result[, robust_z := NA_real_]
  for (group_value in unique(result$group)) {
    idx <- which(result$group == group_value & is.finite(result$value))
    if (length(idx) < 8L) next
    centre <- median(result$value[idx])
    scale <- mad(result$value[idx], center = centre, constant = 1)
    if (!is.finite(scale) || scale <= 0) next
    result$robust_z[idx] <- 0.6745 * (result$value[idx] - centre) / scale
  }
  result[, level := fifelse(abs(robust_z) >= 5, "Extreme",
                            fifelse(abs(robust_z) >= 3.5, "Unusual", "Within peer range"))]
  result[is.finite(robust_z) & abs(robust_z) >= 3.5,
         .(hostname, cluster, profile, metric, value, robust_z = round(robust_z, 2), level)]
}

cops_an_correlations <- function(d) {
  pairs <- list(
    c("CPU utilization", "cpu_pct", "Power", "power_w"),
    c("CPU utilization", "cpu_pct", "CPU temperature", "cpu_temp_c"),
    c("Memory utilization", "memory_pct", "CPU utilization", "cpu_pct"),
    c("Scheduler allocation", "allocation_pct", "Power", "power_w"),
    c("GPU utilization", "gpu_utilization_pct", "GPU power", "gpu_power_w")
  )
  rows <- lapply(pairs, function(pair) {
    complete <- is.finite(d[[pair[2]]]) & is.finite(d[[pair[4]]])
    n <- sum(complete)
    if (n < 8L || length(unique(d[[pair[2]]][complete])) < 2L || length(unique(d[[pair[4]]][complete])) < 2L) {
      return(data.table(comparison = paste(pair[c(1, 3)], collapse = " vs "), n = n,
                        rho = NA_real_, p_value = NA_real_))
    }
    test <- suppressWarnings(cor.test(d[[pair[2]]][complete], d[[pair[4]]][complete],
                                      method = "spearman", exact = FALSE))
    data.table(comparison = paste(pair[c(1, 3)], collapse = " vs "), n = n,
               rho = unname(test$estimate), p_value = test$p.value)
  })
  result <- rbindlist(rows, fill = TRUE)
  result[, adjusted_p := p.adjust(p_value, method = "BH")]
  result[, interpretation := fifelse(!is.finite(rho), "Not testable",
      fifelse(abs(rho) < 0.2, "Very weak", fifelse(abs(rho) < 0.4, "Weak",
      fifelse(abs(rho) < 0.6, "Moderate", "Strong"))))]
  result[]
}

cops_an_cluster_tests <- function(d) {
  metrics <- c("CPU utilization" = "cpu_pct", "Memory utilization" = "memory_pct",
               "Power" = "power_w", "CPU temperature" = "cpu_temp_c",
               "Scheduler allocation" = "allocation_pct")
  rows <- lapply(names(metrics), function(label) {
    column <- metrics[[label]]
    eligible_groups <- d[is.finite(get(column)), .N, by = cluster][N >= 5]$cluster
    sample <- d[cluster %in% eligible_groups & is.finite(get(column))]
    groups <- uniqueN(sample$cluster)
    if (nrow(sample) < 16L || groups < 2L) {
      return(data.table(metric = label, n = nrow(sample), clusters = groups,
                        statistic = NA_real_, p_value = NA_real_, effect_size = NA_real_))
    }
    test <- kruskal.test(sample[[column]], factor(sample$cluster))
    h <- unname(test$statistic)
    eta <- max(0, (h - groups + 1) / (nrow(sample) - groups))
    data.table(metric = label, n = nrow(sample), clusters = groups,
               statistic = h, p_value = test$p.value, effect_size = eta)
  })
  result <- rbindlist(rows, fill = TRUE)
  result[, adjusted_p := p.adjust(p_value, method = "BH")]
  result[, effect_label := fifelse(!is.finite(effect_size), "Not testable",
      fifelse(effect_size < 0.01, "Negligible", fifelse(effect_size < 0.06, "Small",
      fifelse(effect_size < 0.14, "Moderate", "Large"))))]
  result[]
}

cops_report_analytics <- function(rp) {
  if (is.null(rp$nodes_dt)) return(NULL)
  d <- as.data.table(copy(rp$nodes_dt))
  if (!nrow(d)) return(list(nodes_dt = d, descriptive_dt = data.table()))
  server <- d[retirement_eligible == TRUE]

  metrics <- c("CPU utilization (%)" = "cpu_pct", "Memory utilization (%)" = "memory_pct",
               "Power (W)" = "power_w", "CPU temperature (C)" = "cpu_temp_c",
               "Scheduler allocation (%)" = "allocation_pct", "GPU utilization (%)" = "gpu_utilization_pct")
  descriptive <- rbindlist(lapply(seq_along(metrics), function(index) {
    label <- names(metrics)[index]
    values <- server[[metrics[[index]]]]
    summary <- cops_an_summary(values)
    interval <- cops_an_bootstrap_median(values, seed = 1729L + index)
    data.table(metric = label, n = summary$n, missing = summary$missing,
               coverage_pct = round(100 * summary$n / max(length(values), 1L), 1),
               mean = summary$mean, sd = summary$sd, median = summary$median,
               q1 = summary$q1, q3 = summary$q3, p5 = summary$p5, p95 = summary$p95,
               min = summary$min, max = summary$max,
               median_ci_low = interval[1], median_ci_high = interval[2])
  }), fill = TRUE)

  d[, cpu_temp_percentile := cops_an_peer_percentile(cpu_temp_c, profile)]
  d[, power_percentile := cops_an_peer_percentile(power_w, profile)]
  d[, allocation_percentile := cops_an_peer_percentile(allocation_pct, profile)]

  outliers <- rbindlist(list(
    cops_an_outliers(server, "power_w"),
    cops_an_outliers(server, "cpu_temp_c"),
    cops_an_outliers(server, "cpu_pct")
  ), fill = TRUE)
  correlations <- cops_an_correlations(server)
  cluster_tests <- cops_an_cluster_tests(server)
  cluster_descriptive <- server[, .(
    servers = .N,
    observed_cpu = sum(is.finite(cpu_pct)), median_cpu_pct = median(cpu_pct, na.rm = TRUE),
    observed_memory = sum(is.finite(memory_pct)), median_memory_pct = median(memory_pct, na.rm = TRUE),
    observed_power = sum(is.finite(power_w)), median_power_w = median(power_w, na.rm = TRUE),
    observed_temp = sum(is.finite(cpu_temp_c)), median_cpu_temp_c = median(cpu_temp_c, na.rm = TRUE)
  ), by = cluster]
  for (column in c("median_cpu_pct", "median_memory_pct", "median_power_w", "median_cpu_temp_c")) {
    cluster_descriptive[!is.finite(get(column)), (column) := NA_real_]
  }

  list(
    nodes_dt = d,
    descriptive_dt = descriptive,
    correlation_tests = correlations,
    cluster_tests = cluster_tests,
    cluster_descriptive = cluster_descriptive,
    outliers = outliers,
    inference_scope = paste(
      "Exploratory cross-sectional tests compare observed nodes in this snapshot.",
      "They do not estimate future behavior, causal effects, failure probability or remaining useful life."
    )
  )
}
