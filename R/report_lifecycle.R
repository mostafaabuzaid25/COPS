# report_lifecycle.R — conservative, evidence-aware server lifecycle assessment

library(data.table)

cops_lc_clamp <- function(x, lower = 0, upper = 100) {
  out <- as.numeric(x)
  good <- is.finite(out)
  out[good] <- pmax(lower, pmin(upper, out[good]))
  out[!good] <- NA_real_
  out
}

cops_lc_percentile <- function(x, cohort) {
  x <- suppressWarnings(as.numeric(x))
  cohort <- as.character(cohort)
  out <- rep(NA_real_, length(x))
  for (group in unique(cohort)) {
    idx <- which(cohort == group & is.finite(x))
    if (!length(idx)) next
    if (length(idx) == 1L || length(unique(x[idx])) == 1L) {
      out[idx] <- 50
    } else {
      out[idx] <- 100 * rank(x[idx], ties.method = "average") / length(idx)
    }
  }
  round(out, 1)
}

cops_lc_gpu_score <- function(model) {
  value <- toupper(ifelse(is.na(model), "", model))
  score <- rep(NA_real_, length(value))
  score[grepl("B200|GB200", value)] <- 100
  score[is.na(score) & grepl("H200", value)] <- 98
  score[is.na(score) & grepl("H100", value)] <- 95
  score[is.na(score) & grepl("L40S", value)] <- 88
  score[is.na(score) & grepl("A100", value)] <- 84
  score[is.na(score) & grepl("L40|A40", value)] <- 74
  score[is.na(score) & grepl("A30", value)] <- 68
  score[is.na(score) & grepl("A10|A2", value)] <- 62
  score[is.na(score) & grepl("V100", value)] <- 52
  score[is.na(score) & grepl("RTX.*2080|2080", value)] <- 42
  score[is.na(score) & grepl("P100", value)] <- 35
  score[is.na(score) & nzchar(value)] <- 50
  score
}

cops_lc_platform_score <- function(os_name, os_version) {
  name <- tolower(ifelse(is.na(os_name), "", os_name))
  major <- suppressWarnings(as.numeric(sub("^([0-9]+).*$", "\\1", ifelse(is.na(os_version), "", os_version))))
  score <- rep(NA_real_, length(name))
  enterprise_linux <- grepl("rhel|red hat|rocky|alma|centos", name)
  score[enterprise_linux & major >= 9] <- 100
  score[enterprise_linux & major == 8] <- 75
  score[enterprise_linux & major == 7] <- 30
  score[enterprise_linux & major < 7] <- 15
  score[!enterprise_linux & nzchar(name)] <- 60
  score
}

cops_lc_bios_date_score <- function(bios_date) {
  # Per-element parse: a bare as.Date() on the vector throws when ANY
  # element is non-ISO (uncontained stop()), and one bad vendor stamp
  # would otherwise take every node's score with it.  Unparseable or
  # empty elements degrade to NA individually.
  date <- if (inherits(bios_date, "Date")) bios_date else as.Date(
    vapply(as.character(bios_date), function(x) {
      d <- tryCatch(suppressWarnings(as.Date(x)), error = function(e) NULL)
      if (is.null(d) || !length(d) || is.na(d)) NA_real_ else as.numeric(d)
    }, numeric(1)), origin = "1970-01-01")
  age_years <- as.numeric(difftime(Sys.Date(), date, units = "days")) / 365.25
  score <- ifelse(is.na(age_years), NA_real_,
                  ifelse(age_years <= 3, 100,
                         ifelse(age_years <= 5, 80,
                                ifelse(age_years <= 7, 60,
                                       ifelse(age_years <= 9, 40, 20)))))
  cops_lc_clamp(score)
}

cops_lc_weighted <- function(components, weights) {
  matrix <- as.matrix(components[, names(weights), with = FALSE])
  storage.mode(matrix) <- "numeric"
  observed <- is.finite(matrix)
  weighted <- matrix * matrix(rep(weights, each = nrow(matrix)), nrow = nrow(matrix))
  numerator <- rowSums(ifelse(observed, weighted, 0), na.rm = TRUE)
  denominator <- rowSums(observed * matrix(rep(weights, each = nrow(matrix)), nrow = nrow(matrix)))
  ifelse(denominator > 0, numerator / denominator, NA_real_)
}

cops_lc_score_class <- function(score) {
  ifelse(is.na(score), "Insufficient Evidence",
         ifelse(score >= 75, "Retain",
                ifelse(score >= 60, "Retain / Monitor",
                       ifelse(score >= 45, "Lifecycle Review", "Retirement Review"))))
}

cops_lc_reason <- function(retirement_eligible, evidence_completeness, operational_score,
                           capability_score, platform_score, bios_date_score,
                           allocation_snapshot_score) {
  if (!isTRUE(retirement_eligible)) return("Infrastructure asset; server retirement model does not apply")
  if (is.finite(evidence_completeness) && evidence_completeness < 0.45) {
    return("Too few inventory and telemetry fields for a defensible assessment")
  }
  reasons <- character()
  if (is.finite(operational_score) && operational_score < 45) reasons <- c(reasons, "operational remediation required")
  if (is.finite(capability_score) && capability_score < 35) reasons <- c(reasons, "low capacity relative to same-type peers")
  if (is.finite(platform_score) && platform_score < 50) reasons <- c(reasons, "older operating-system major version")
  if (is.finite(bios_date_score) && bios_date_score < 50) reasons <- c(reasons, "older BIOS release-date proxy")
  if (is.finite(allocation_snapshot_score) && allocation_snapshot_score < 35) reasons <- c(reasons, "low allocation in this snapshot")
  if (!length(reasons)) reasons <- "no material concern in observed snapshot fields"
  paste(reasons, collapse = "; ")
}

cops_report_lifecycle <- function(data, nodes_dt = NULL) {
  if (is.null(nodes_dt)) stop("nodes_dt is required for lifecycle assessment")
  d <- as.data.table(copy(nodes_dt))
  if (!nrow(d)) return(d)

  d[, core_peer_score := cops_lc_percentile(cpu_cores, profile)]
  d[, memory_peer_score := cops_lc_percentile(memory_total_mb, profile)]
  d[, gpu_model_score := cops_lc_gpu_score(gpu_models)]
  d[, gpu_count_score := cops_lc_percentile(gpu_count, profile)]

  cpu_cap <- cops_lc_weighted(d[, .(core_peer_score, memory_peer_score)],
                              c(core_peer_score = 0.55, memory_peer_score = 0.45))
  gpu_cap <- cops_lc_weighted(d[, .(gpu_model_score, gpu_count_score, core_peer_score, memory_peer_score)],
                              c(gpu_model_score = 0.50, gpu_count_score = 0.20,
                                core_peer_score = 0.15, memory_peer_score = 0.15))
  d[, capability_score := ifelse(profile == "GPU", gpu_cap, cpu_cap)]

  d[, health_component := fifelse(health_state %in% c("HEALTHY", "OK"), 100,
                                  fifelse(health_state %in% c("WARNING", "DEGRADED"), 60,
                                          fifelse(health_state %in% c("CRITICAL", "UNHEALTHY"), 20, NA_real_)))]
  d[, power_component := fifelse(power_state == "on", 100,
                                 fifelse(power_state == "off", 25, NA_real_))]
  d[, ssh_component := fifelse(ssh_status %in% c("reachable", "ok", "collected"), 100,
                               fifelse(ssh_status == "unreachable", 20, NA_real_))]
  d[, slurm_component := fifelse(grepl("DOWN|INVALID|FAIL", slurm_state), 20,
                                 fifelse(grepl("DRAIN", slurm_state), 55,
                                         fifelse(slurm_state != "UNKNOWN", 100, NA_real_)))]
  d[, finding_component := pmax(0, 100 - 25 * rec_critical - 10 * rec_high - 3 * rec_medium)]
  d[, operational_score := cops_lc_weighted(.SD,
      c(health_component = 0.20, power_component = 0.20, ssh_component = 0.20,
        slurm_component = 0.20, finding_component = 0.20)),
    .SDcols = c("health_component", "power_component", "ssh_component", "slurm_component", "finding_component")]

  d[, platform_score := cops_lc_platform_score(os_name, os_version)]
  d[, support_score := platform_score]
  d[, bios_date_score := cops_lc_bios_date_score(bios_date)]
  d[, age_score := bios_date_score]
  d[, allocation_snapshot_score := fifelse(is.finite(allocation_pct), pmax(20, pmin(100, 20 + 0.8 * allocation_pct)), NA_real_)]
  d[, capacity_per_current_watt := fifelse(is.finite(power_w) & power_w > 0 & is.finite(cpu_cores),
                                           (cpu_cores + fifelse(is.finite(gpu_count), gpu_count * 32, 0)) / power_w,
                                           NA_real_)]
  d[, efficiency_proxy_score := cops_lc_percentile(capacity_per_current_watt, profile)]
  d[, compute_per_watt := capacity_per_current_watt]

  component_names <- c("capability_score", "operational_score", "platform_score",
                       "bios_date_score", "allocation_snapshot_score", "efficiency_proxy_score")
  main_weights <- c(capability_score = 0.25, operational_score = 0.30, platform_score = 0.15,
                    bios_date_score = 0.10, allocation_snapshot_score = 0.10,
                    efficiency_proxy_score = 0.10)
  lifecycle_weights <- c(capability_score = 0.20, operational_score = 0.20, platform_score = 0.25,
                         bios_date_score = 0.20, allocation_snapshot_score = 0.05,
                         efficiency_proxy_score = 0.10)
  operations_weights <- c(capability_score = 0.20, operational_score = 0.45, platform_score = 0.10,
                          bios_date_score = 0.05, allocation_snapshot_score = 0.15,
                          efficiency_proxy_score = 0.05)
  d[, evaluation_score := round(cops_lc_weighted(.SD, main_weights), 1), .SDcols = component_names]
  d[, score_lifecycle_heavy := round(cops_lc_weighted(.SD, lifecycle_weights), 1), .SDcols = component_names]
  d[, score_operations_heavy := round(cops_lc_weighted(.SD, operations_weights), 1), .SDcols = component_names]
  score_matrix <- as.matrix(d[, .(evaluation_score, score_lifecycle_heavy, score_operations_heavy)])
  d[, score_low := round(apply(score_matrix, 1, function(x) if (any(is.finite(x))) min(x, na.rm = TRUE) else NA_real_), 1)]
  d[, score_high := round(apply(score_matrix, 1, function(x) if (any(is.finite(x))) max(x, na.rm = TRUE) else NA_real_), 1)]

  evidence_fields <- c("manufacturer", "model", "serial", "bios_date", "cpu_model", "cpu_cores",
                       "memory_total_mb", "os_version", "power_w", "allocation_pct")
  evidence_matrix <- do.call(cbind, lapply(evidence_fields, function(column) {
    value <- d[[column]]
    if (inherits(value, "Date") || is.numeric(value)) is.finite(as.numeric(value)) else !is.na(value) & nzchar(trimws(as.character(value)))
  }))
  d[, evidence_completeness := round(rowMeans(evidence_matrix), 2)]
  d[, retirement_confidence := fifelse(evidence_completeness >= 0.80, "Moderate",
                                       fifelse(evidence_completeness >= 0.60, "Limited", "Low"))]
  d[, decision_evidence := "Snapshot-only; validate with 90-day telemetry and commercial lifecycle records"]

  d[, retirement_class := cops_lc_score_class(evaluation_score)]
  d[retirement_eligible != TRUE, retirement_class := "Not Assessed"]
  d[retirement_eligible == TRUE & evidence_completeness < 0.45, retirement_class := "Insufficient Evidence"]
  d[retirement_eligible == TRUE & evidence_completeness >= 0.45 & is.finite(operational_score) & operational_score < 45,
    retirement_class := "Remediate Before Lifecycle Decision"]
  d[, sensitivity_stable := cops_lc_score_class(score_low) == cops_lc_score_class(score_high)]
  d[, sensitivity_label := fifelse(sensitivity_stable, "Stable across tested weights", "Weight-sensitive")]
  d[, decision := fifelse(retirement_class == "Retain", "KEEP",
                          fifelse(retirement_class == "Retain / Monitor", "KEEP_MONITOR",
                                  fifelse(retirement_class %in% c("Lifecycle Review", "Retirement Review"),
                                          "REVIEW_RETIREMENT", "REVIEW")))]
  d[, primary_review_category := fifelse(retirement_class == "Retirement Review", "REVIEW_RETIREMENT",
                                         fifelse(retirement_class == "Lifecycle Review", "REVIEW_LIFECYCLE",
                                                 fifelse(retirement_class == "Remediate Before Lifecycle Decision",
                                                         "REMEDIATE_FIRST", "NONE")))]
  d[, review_categories := primary_review_category]
  d[, lifecycle_reason := mapply(
    cops_lc_reason, retirement_eligible, evidence_completeness, operational_score,
    capability_score, platform_score, bios_date_score, allocation_snapshot_score,
    USE.NAMES = FALSE
  )]
  d[, gpu_model := gpu_models]
  d[, hardware_capability_score := capability_score]
  d[, reliability_score := operational_score]
  d[]
}
