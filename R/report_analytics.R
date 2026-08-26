# R/report_analytics.R — descriptive statistics, peer percentiles,
# Pareto analysis, and outlier detection for the Data Center Report.
#
# All functions are defensive: missing data is preserved as NA, never
# silently converted to zero.

library(data.table)

`%||%` <- function(x, y) if (is.null(x) || length(x) == 0) y else x

cops_an_numeric <- function(x) {
  x <- suppressWarnings(as.numeric(x))
  x[is.infinite(x)] <- NA_real_
  x
}

cops_an_stats <- function(x) {
  x <- cops_an_numeric(x)
  x <- x[!is.na(x)]
  if (length(x) == 0L) {
    return(list(n = 0L, mean = NA, median = NA, min = NA, max = NA,
                sd = NA, variance = NA, cv = NA, q1 = NA, q3 = NA,
                iqr = NA, p5 = NA, p95 = NA, skewness = NA, kurtosis = NA))
  }
  q <- quantile(x, probs = c(0, 0.05, 0.25, 0.5, 0.75, 0.95, 1), na.rm = TRUE)
  list(
    n = length(x),
    mean = mean(x),
    median = median(x),
    min = q[1],
    max = q[7],
    sd = if (length(x) > 1) sd(x) else NA_real_,
    variance = if (length(x) > 1) var(x) else NA_real_,
    cv = if (mean(x, na.rm = TRUE) != 0) sd(x) / mean(x, na.rm = TRUE) else NA_real_,
    q1 = q[3],
    q3 = q[5],
    iqr = IQR(x, na.rm = TRUE),
    p5 = q[2],
    p95 = q[6],
    skewness = if (length(x) > 2) {
      n <- length(x)
      m <- mean(x)
      s <- sd(x)
      if (s == 0 || n < 3) NA_real_ else (sum((x - m)^3) / n) / (s^3)
    } else NA_real_,
    kurtosis = if (length(x) > 2) {
      n <- length(x)
      m <- mean(x)
      s <- sd(x)
      if (s == 0 || n < 4) NA_real_ else (sum((x - m)^4) / n) / (s^4) - 3
    } else NA_real_
  )
}

# Calculate peer percentiles within a cohort column.
cops_an_peer_percentile <- function(x, cohort) {
  x <- cops_an_numeric(x)
  if (length(x) == 0L) return(numeric())
  out <- rep(NA_real_, length(x))
  for (c in unique(cohort)) {
    i <- which(cohort == c)
    vals <- x[i]
    if (length(vals[!is.na(vals)]) == 0L) next
    if (length(vals[!is.na(vals)]) == 1L) {
      out[i] <- 50
      next
    }
    out[i] <- round(100 * ecdf(vals)(vals), 1)
  }
  out
}

# Pareto analysis: which items account for top fraction of a metric.
cops_an_pareto <- function(d, by, metric, top = 0.20) {
  if (nrow(d) == 0L || !(by %in% names(d)) || !(metric %in% names(d))) return(NULL)
  d <- as.data.table(d)
  d[[metric]] <- cops_an_numeric(d[[metric]])
  agg <- d[, .(value = sum(get(metric), na.rm = TRUE)), by = by]
  agg <- agg[order(-value)]
  agg[, cum := cumsum(value)]
  agg[, cum_pct := 100 * cum / sum(value, na.rm = TRUE)]
  agg[, contributor := fifelse(cum_pct <= 100 * top, "Top 20%", "Rest")]
  agg
}

# Robust outlier detection using MAD and percentile thresholds.
cops_an_outliers <- function(d, col, by = NULL) {
  if (nrow(d) == 0L || !(col %in% names(d))) return(NULL)
  d <- as.data.table(copy(d))
  d[[col]] <- cops_an_numeric(d[[col]])
  d$outlier_group <- if (is.null(by) || !(by %in% names(d))) "all" else as.character(d[[by]])
  d$outlier_flag <- "none"
  d$outlier_level <- "informational"
  for (g in unique(d$outlier_group)) {
    i <- which(d$outlier_group == g)
    vals <- d[[col]][i]
    vals <- vals[!is.na(vals)]
    if (length(vals) < 5L) next
    med <- median(vals, na.rm = TRUE)
    mad <- median(abs(vals - med), na.rm = TRUE)
    thresh <- if (mad == 0) 0 else 3.5 * mad
    d$outlier_level[i] <- ifelse(
      is.na(d[[col]][i]), "none",
      ifelse(
        abs(d[[col]][i] - med) > 4 * thresh, "critical",
        ifelse(
          abs(d[[col]][i] - med) > 2 * thresh, "warning",
          ifelse(
            abs(d[[col]][i] - med) > thresh, "unusual", "none"
          )
        )
      )
    )
  }
  d$outlier_flag <- ifelse(d$outlier_level != "none", col, "none")
  d
}

# Correlation matrix for key numeric fields.
cops_an_correlation <- function(d, method = "spearman") {
  if (nrow(d) == 0L) return(NULL)
  num_cols <- names(d)[sapply(d, is.numeric)]
  nums <- d[, .SD, .SDcols = num_cols]
  enough <- sapply(nums, function(x) sum(!is.na(x)) > 3)
  keep <- names(nums)[enough]
  if (length(keep) < 2L) return(NULL)
  nums <- d[, .SD, .SDcols = keep]
  res <- cor(nums, use = "pairwise.complete.obs", method = method)
  res <- round(res, 2)
  res
}

# High-level report analytics entry point -------------------------------------

cops_report_analytics <- function(rp) {
  if (is.null(rp) || !is.data.frame(rp$nodes_dt)) return(NULL)
  d <- as.data.table(rp$nodes_dt)

  # Descriptive stats for major metrics
  stats <- list(
    cpu_util = cops_an_stats(d$cpu_pct),
    memory_util = cops_an_stats(d$memory_pct),
    power = cops_an_stats(d$power_w),
    cpu_temp = cops_an_stats(d$cpu_temp_c),
    inlet_temp = cops_an_stats(d$inlet_temp_c),
    evaluation_score = cops_an_stats(d$evaluation_score),
    compute_per_watt = cops_an_stats(d$compute_per_watt)
  )

  # Peer percentiles
  d$cpu_temp_percentile <- cops_an_peer_percentile(d$cpu_temp_c, d$type)
  d$power_percentile <- cops_an_peer_percentile(d$power_w, d$type)
  d$compute_per_watt_percentile <- cops_an_peer_percentile(d$compute_per_watt, d$type)
  d$reliability_percentile <- cops_an_peer_percentile(d$reliability_score, d$type)

  # Pareto analyses
  pareto <- list(
    power_by_node = cops_an_pareto(d, "hostname", "power_w"),
    errors_by_node = cops_an_pareto(d, "hostname", "journal_errors_24h"),
    compute_by_node = cops_an_pareto(d, "hostname", "total_compute_gflops")
  )

  # Outliers
  outliers <- list(
    power = cops_an_outliers(d, "power_w", "cluster"),
    cpu_temp = cops_an_outliers(d, "cpu_temp_c", "cluster"),
    cpu_util = cops_an_outliers(d, "cpu_pct", "cluster")
  )

  # Correlations
  corr <- cops_an_correlation(d[, .(cpu_pct, memory_pct, power_w, cpu_temp_c,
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
