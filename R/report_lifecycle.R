# R/report_lifecycle.R — Lifecycle / retirement assessment for COPS nodes

library(data.table)

`%||%` <- function(x, y) if (is.null(x) || length(x) == 0) y else x
#
# Adapts the scoring methodology from the HPC Node Lifecycle Evaluation qmd.
# Uses OS/SSH-collected data first, then BMC/IPMI as a supplement.
# Every score and metric is explained and labelled as measured/estimated.

# Safe extraction helpers -----------------------------------------------------

ksl_lc_or <- function(x, default = NA_character_) {
  if (is.null(x) || length(x) == 0L) return(as.character(default))
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(default) else v
}

ksl_lc_num <- function(x, default = NA_real_) {
  if (is.null(x)) return(default)
  v <- suppressWarnings(as.numeric(x[1L]))
  if (length(v) == 0L || is.na(v) || !is.finite(v)) default else v
}

ksl_lc_clean_text <- function(x) {
  x <- as.character(x)
  x[is.na(x)] <- "NA"
  x
}

ksl_lc_clamp <- function(x, min_value = 0, max_value = 100) {
  pmax(min_value, pmin(max_value, x, na.rm = TRUE))
}

# Model/score look-ups --------------------------------------------------------

ksl_lc_score_gpu_model <- function(model) {
  model <- toupper(ksl_lc_clean_text(model))
  score <- ifelse(grepl("L40S", model), 100,
           ifelse(grepl("A40", model), 85,
           ifelse(grepl("V100", model), 70,
           ifelse(grepl("2080", model), 55,
           ifelse(grepl("P100", model), 40,
           ifelse(grepl("UNABLE|UNKNOWN|ERROR|NA", model), 10, 30))))))
  as.numeric(score)
}

ksl_lc_gpu_gflops_lookup <- function(model) {
  model <- toupper(ksl_lc_clean_text(model))
  gflops <- ifelse(grepl("L40S", model), 91600,
            ifelse(grepl("A40", model), 37400,
            ifelse(grepl("V100", model), 15700,
            ifelse(grepl("2080", model), 13450,
            ifelse(grepl("P100", model), 9300,
            ifelse(grepl("UNABLE|UNKNOWN|ERROR|NA", model), 0, 5000))))))
  as.numeric(gflops)
}

ksl_lc_score_cpu_model <- function(model) {
  model <- toupper(ksl_lc_clean_text(model))
  score <- ifelse(grepl("GOLD 5418", model), 100,
           ifelse(grepl("EPYC 7502", model), 85,
           ifelse(grepl("GOLD 6226", model), 75,
           ifelse(grepl("E5-2640|E5-2630", model), 45, 50))))
  as.numeric(score)
}

ksl_lc_score_os_support <- function(os, kernel) {
  os <- toupper(ksl_lc_clean_text(os))
  kernel <- ksl_lc_clean_text(kernel)
  os_score <- ifelse(grepl("RED HAT ENTERPRISE LINUX 9", os), 100,
              ifelse(grepl("RED HAT ENTERPRISE LINUX 8", os), 75,
              ifelse(grepl("RED HAT ENTERPRISE LINUX 7", os), 40, 50)))
  kernel_score <- ifelse(grepl("^5\\.", kernel), 100,
                  ifelse(grepl("^4\\.18", kernel), 75,
                  ifelse(grepl("^3\\.", kernel), 40, 50)))
  (os_score + kernel_score) / 2
}

ksl_lc_score_bios_age <- function(bios_date, fallback_generation_score) {
  bios_date <- ksl_lc_clean_text(bios_date)
  parsed_date <- suppressWarnings(as.Date(bios_date, format = "%m/%d/%Y"))
  current_date <- Sys.Date()
  age_years <- suppressWarnings(
    as.numeric(difftime(current_date, parsed_date, units = "days")) / 365.25
  )
  score <- ifelse(
    is.na(age_years),
    fallback_generation_score,
    ifelse(
      age_years <= 3, 100,
      ifelse(
        age_years <= 5, 80,
        ifelse(
          age_years <= 7, 60,
          ifelse(age_years <= 9, 40, 20)
        )
      )
    )
  )
  as.numeric(score)
}

# Lifecycle extraction --------------------------------------------------------

ksl_lc_extract_df <- function(data, nodes_dt = NULL) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  if (length(nodes) == 0L) {
    return(data.table(
      hostname = character(), gpu_model = character(), cpu_model = character(),
      os = character(), kernel = character(), bios_date = character(),
      slurm_state = character(), uptime_days = numeric(), cpu_sockets = numeric(),
      cpu_cores_per_socket = numeric(), cpu_threads = numeric(), mem_gb = numeric(),
      load_1min = numeric(), cpu_util_now_pct = numeric(), root_used_pct = numeric(),
      gpu_count = numeric(), gpu_util_pct = numeric(), gpu_power_w = numeric(),
      gpu_power_limit_w = numeric(), total_power_w = numeric(),
      system_failed_units = numeric(), journal_errors_24h = numeric(),
      slurm_cpu_alloc = numeric(), slurm_cpu_total = numeric(), slurm_cpu_load = numeric(),
      slurm_real_mem_mb = numeric(), slurm_alloc_mem_mb = numeric(), slurm_free_mem_mb = numeric()
    ))
  }

  rows <- lapply(names(nodes), function(nm) {
    nd <- nodes[[nm]]
    inv <- if (is.null(nd$ssh) || is.null(nd$ssh$inventory)) list() else nd$ssh$inventory
    os <- if (is.null(nd$os)) list() else nd$os
    bmc <- if (is.null(nd$bmc)) list() else nd$bmc

    gpu_models <- c()
    if (!is.null(inv$gpu$models) && length(inv$gpu$models) > 0L) {
      gpu_models <- as.character(unlist(inv$gpu$models))
    } else if (!is.null(nd$gpu$devices) && length(nd$gpu$devices) > 0L) {
      gpu_models <- vapply(nd$gpu$devices, function(g) as.character(g$model %||% ""), character(1))
    }
    gpu_model <- if (length(gpu_models) > 0L) gpu_models[1] else NA_character_

    cpu_model <- ksl_lc_or(inv$system$cpu_model,
                           ksl_lc_or(inv$processors[[1]]$version, ""))

    os_name <- ksl_lc_or(os$pretty_name, ksl_lc_or(os$name, ""))
    kernel <- ksl_lc_or(os$kernel, "")
    bios_date <- ksl_lc_or(inv$bios$date, "")

    slurm_state <- ksl_lc_or(nd$slurm$state, "UNKNOWN")

    total_mem_mb <- ksl_lc_num(inv$memory$total_mb, 0)
    mem_gb <- if (total_mem_mb > 0) total_mem_mb / 1024 else 0

    cpu_cores <- ksl_lc_num(inv$cpu$total_cores, 0)
    cpu_sockets <- ksl_lc_num(inv$system$cpu_sockets, 1)
    cpu_cores_per_socket <- if (cpu_sockets > 0) cpu_cores / cpu_sockets else cpu_cores
    cpu_threads <- ksl_lc_num(inv$system$cpu_threads, cpu_cores)

    gpu_count <- ksl_lc_num(inv$gpu$count, 0)

    total_power_w <- ksl_lc_num(bmc$power_w$value, ksl_lc_num(nd$power_w, 0))
    gpu_power_w <- ksl_lc_num(bmc$gpu_power_w$value, 0)
    gpu_power_limit_w <- ksl_lc_num(bmc$gpu_power_limit_w$value, 0)

    list(
      hostname = nm,
      gpu_model = gpu_model,
      cpu_model = cpu_model,
      os = os_name,
      kernel = kernel,
      bios_date = bios_date,
      slurm_state = slurm_state,
      uptime_days = ksl_lc_num(os$uptime_days, 0),
      cpu_sockets = cpu_sockets,
      cpu_cores_per_socket = cpu_cores_per_socket,
      cpu_threads = cpu_threads,
      mem_gb = mem_gb,
      load_1min = ksl_lc_num(os$load_1min, 0),
      cpu_util_now_pct = ksl_lc_num(os$cpu_pct$value, 0),
      root_used_pct = ksl_lc_num(nd$filesystems[[1]]$used_percent, 0),
      gpu_count = gpu_count,
      gpu_util_pct = ksl_lc_num(os$gpu_pct$value, 0),
      gpu_power_w = gpu_power_w,
      gpu_power_limit_w = gpu_power_limit_w,
      total_power_w = total_power_w,
      system_failed_units = ksl_lc_num(os$failed_units, 0),
      journal_errors_24h = ksl_lc_num(os$journal_errors_24h, 0),
      slurm_cpu_alloc = ksl_lc_num(nd$slurm$cpu_allocated, 0),
      slurm_cpu_total = ksl_lc_num(nd$slurm$cpu_total, 0),
      slurm_cpu_load = ksl_lc_num(nd$slurm$cpu_load, 0),
      slurm_real_mem_mb = ksl_lc_num(nd$slurm$memory_total_mb, 0),
      slurm_alloc_mem_mb = ksl_lc_num(nd$slurm$memory_allocated_mb, 0),
      slurm_free_mem_mb = ksl_lc_num(nd$slurm$memory_free_mb, 0)
    )
  })

  as.data.table(do.call(rbind, c(lapply(rows, as.data.frame, stringsAsFactors = FALSE), list(make.row.names = FALSE))))
}

# Scoring ----------------------------------------------------------------------

ksl_lc_score <- function(df) {
  df$gpu_model <- as.character(df$gpu_model)
  df$cpu_model <- as.character(df$cpu_model)

  df$gpu_score <- ksl_lc_score_gpu_model(df$gpu_model)
  df$cpu_score <- ksl_lc_score_cpu_model(df$cpu_model)

  df$hardware_capability_score <- ksl_lc_clamp(
    (0.70 * df$gpu_score) + (0.30 * df$cpu_score)
  )

  df$gpu_gflops_each <- ksl_lc_gpu_gflops_lookup(df$gpu_model)
  df$gpu_count <- ifelse(is.na(df$gpu_count), 0, df$gpu_count)
  df$total_gpu_gflops <- ifelse(df$gpu_count > 0, df$gpu_gflops_each * df$gpu_count, 0)

  # CPU-only contribution: documented proxy.
  df$cpu_compute_gflops <- (df$cpu_threads %||% 0) * 1000 * (df$cpu_score / 100)
  df$total_compute_gflops <- df$total_gpu_gflops + df$cpu_compute_gflops

  # Power for efficiency: prefer total, then GPU limit, then GPU measured.
  df$power_for_compute <- ifelse(
    !is.na(df$total_power_w) & df$total_power_w > 0,
    df$total_power_w,
    ifelse(
      !is.na(df$gpu_power_limit_w) & df$gpu_power_limit_w > 0,
      df$gpu_power_limit_w,
      ifelse(
        !is.na(df$gpu_power_w) & df$gpu_power_w > 0,
        df$gpu_power_w,
        NA_real_
      )
    )
  )

  df$compute_per_watt <- ifelse(
    !is.na(df$power_for_compute) & df$power_for_compute > 0,
    df$total_compute_gflops / df$power_for_compute,
    NA_real_
  )

  max_cpw <- max(df$compute_per_watt, na.rm = TRUE)
  if (!is.finite(max_cpw) || max_cpw <= 0) max_cpw <- 1

  df$compute_per_watt_score <- ifelse(
    !is.na(df$compute_per_watt),
    ksl_lc_clamp((df$compute_per_watt / max_cpw) * 100),
    0
  )

  failed <- ifelse(is.na(df$system_failed_units), 0, df$system_failed_units)
  jerr <- ifelse(is.na(df$journal_errors_24h), 0, df$journal_errors_24h)
  df$reliability_score <- ksl_lc_clamp(
    100 - (failed * 8) - (log10(jerr + 1) * 20)
  )

  df$support_score <- ksl_lc_clamp(
    ksl_lc_score_os_support(df$os, df$kernel)
  )

  generation_fallback <- (0.60 * df$gpu_score) + (0.40 * df$cpu_score)
  df$age_score <- ksl_lc_clamp(
    ksl_lc_score_bios_age(df$bios_date, generation_fallback)
  )

  state <- toupper(ksl_lc_clean_text(df$slurm_state))
  df$state_penalty <- ifelse(
    grepl("INVALID|DOWN", state), 10,
    ifelse(
      grepl("DRAIN", state), 5,
      ifelse(grepl("PLANNED", state), 1, 0)
    )
  )

  df$evaluation_score <- with(df,
    (0.45 * compute_per_watt_score) +
    (0.25 * hardware_capability_score) +
    (0.15 * reliability_score) +
    (0.10 * support_score) +
    (0.05 * age_score) -
    state_penalty
  )

  df$evaluation_score <- round(ksl_lc_clamp(df$evaluation_score), 1)

  df$decision <- ifelse(
    df$evaluation_score >= 60,
    "KEEP",
    ifelse(
      df$evaluation_score >= 35,
      "KEEP_MONITOR",
      ifelse(
        df$evaluation_score >= 20,
        "REVIEW_RETIREMENT",
        "RETIRE_OR_REPAIR"
      )
    )
  )

  df$review_categories <- "NONE"

  add_cat <- function(existing, condition, label) {
    ifelse(
      condition,
      ifelse(
        is.na(existing) | existing == "" | existing == "NONE",
        label,
        paste(existing, label, sep = ";")
      ),
      existing
    )
  }

  df$review_categories <- add_cat(
    df$review_categories,
    df$total_compute_gflops < 30000 & df$gpu_count + df$cpu_threads > 0,
    "REVIEW_LOW_COMPUTE"
  )
  df$review_categories <- add_cat(
    df$review_categories,
    !is.na(df$compute_per_watt) & df$compute_per_watt < 25 & df$gpu_count + df$cpu_threads > 0,
    "REVIEW_POWER_EFFICIENCY"
  )
  df$review_categories <- add_cat(
    df$review_categories,
    df$reliability_score < 50,
    "REVIEW_RELIABILITY"
  )
  df$review_categories <- add_cat(
    df$review_categories,
    df$support_score < 60,
    "REVIEW_SUPPORT"
  )
  df$review_categories <- add_cat(
    df$review_categories,
    df$age_score < 30,
    "REVIEW_HARDWARE_AGE"
  )
  df$review_categories <- add_cat(
    df$review_categories,
    grepl("DRAIN", state),
    "REVIEW_DRAINED_NODE"
  )
  df$review_categories <- add_cat(
    df$review_categories,
    grepl("INVALID|DOWN", state),
    "REPAIR_REQUIRED"
  )

  df$primary_review_category <- sapply(
    strsplit(df$review_categories, ";", fixed = TRUE),
    function(x) {
      if (length(x) == 0 || x[1] == "" || x[1] == "NONE") "NONE" else x[1]
    }
  )

  # Confidence based on data completeness
  df$completeness <- 0
  for (col in c("cpu_model", "gpu_model", "os", "kernel", "bios_date",
                "total_power_w", "cpu_util_now_pct", "slurm_state")) {
    if (col %in% names(df)) {
      df$completeness <- df$completeness + as.integer(
        !is.na(df[[col]]) & df[[col]] != "" & df[[col]] != 0
      )
    }
  }
  df$retirement_confidence <- ifelse(
    df$completeness >= 7, "High",
    ifelse(df$completeness >= 4, "Medium", "Low")
  )

  # Management-friendly classification
  df$retirement_class <- with(df, ifelse(
    decision == "KEEP", "Retain",
    ifelse(
      decision == "KEEP_MONITOR", "Monitor",
      ifelse(
        decision == "REVIEW_RETIREMENT" & primary_review_category %in% c("REVIEW_LOW_COMPUTE", "REVIEW_POWER_EFFICIENCY"), "Optimize",
        ifelse(
          decision == "REVIEW_RETIREMENT" & primary_review_category %in% c("REVIEW_DRAINED_NODE", "REPAIR_REQUIRED"), "Plan Replacement",
          ifelse(
            decision == "REVIEW_RETIREMENT", "Consolidation Candidate",
            "High Retirement Priority"
          )
        )
      )
    )
  ))

  df
}

# Main entry point --------------------------------------------------------------

ksl_report_lifecycle <- function(data, nodes_dt = NULL) {
  lc <- ksl_lc_extract_df(data, nodes_dt)
  lc <- ksl_lc_score(lc)
  keep <- lc[, c("hostname", "gpu_model", "cpu_model", "gpu_score", "cpu_score",
                 "hardware_capability_score", "total_compute_gflops", "compute_per_watt",
                 "compute_per_watt_score", "reliability_score", "support_score", "age_score",
                 "evaluation_score", "decision", "review_categories", "primary_review_category",
                 "retirement_confidence", "retirement_class")]
  if (is.null(nodes_dt)) return(keep)
  merge(nodes_dt, keep, by = "hostname", all.x = TRUE, sort = FALSE)
}
