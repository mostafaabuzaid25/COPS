# tests/test-rule-suggested-name.R — Regression tests for generated rule names
# and notification email validation.

suppressPackageStartupMessages(library(shiny))
source("R/utils.R")
source("R/profile_registry.R")
source("R/site.R")
source("R/notification_config.R")
source("R/notification_time.R")
source("R/metric_registry.R")
source("R/rule_engine.R")
source("R/ui_components.R")  # cops_action_button() — design-system buttons
source("R/rule_ui.R")

cat("suggested name basic: ")
r <- list(metric = "cpu_temp_max_c", operator = ">=", threshold = "85",
          threshold2 = "", scope_type = "all", scope_value = "")
n <- cops_rule_suggested_name(r)
stopifnot(identical(n, "CPU Temperature (max) | All infrastructure | >= 85"))
cat("OK\n")

cat("batch history presentation: ")
event_rows <- data.frame(
  event_id = "EVB-b1426dd8d5a25d00310d2fcaff05378d",
  status = "OPEN",
  current_value = paste(rep("TRIGGERED", 16), collapse = ","),
  triggered_at = "2026-08-27T19:45:09-0400",
  resolved_at = NA_character_, occurrence_count = 16L,
  metadata = '{"window_start":"Aug 27, 2026 07:40 PM EDT","window_end":"Aug 27, 2026 07:45 PM EDT","triggered":16,"recovered":0}',
  stringsAsFactors = FALSE)
history <- cops_rule_event_history(event_rows)
stopifnot(nrow(history) == 1, history$Hosts == 16L, history$Triggered == 16L,
          history$Recovered == 0L, history$State == "Active",
          !grepl("TRIGGERED,TRIGGERED", paste(history, collapse = ""), fixed = TRUE),
          grepl("EDT", history$Window, fixed = TRUE))
cat("OK\n")

cat("generated name detection: ")
generated <- list(metric = "gpu_temp", operator = ">", threshold = "85",
                  threshold2 = "", scope_type = "all", scope_value = "")
generated$name <- cops_rule_suggested_name(generated)
custom <- generated
custom$name <- "GPU burn-in warning"
stopifnot(cops_rule_name_is_generated(generated), !cops_rule_name_is_generated(custom))
cat("OK\n")

cat("suggested name scope cluster: ")
r <- list(metric = "bmc_status", operator = "becomes_unavailable",
          threshold = "", threshold2 = "", scope_type = "cluster",
          scope_value = "pioneer")
n <- cops_rule_suggested_name(r)
stopifnot(identical(n, "BMC Status | Cluster pioneer | becomes unavailable"))
cat("OK\n")

cat("suggested name between: ")
r <- list(metric = "gpu_temp", operator = "between", threshold = "70",
          threshold2 = "85", scope_type = "all", scope_value = "")
n <- cops_rule_suggested_name(r)
stopifnot(identical(n, "GPU Temperature (max) | All infrastructure | between 70 and 85"))
cat("OK\n")

cat("curated overview metrics: ")
choices <- cops_rule_overview_metric_choices()
ids <- unname(unlist(choices, use.names = FALSE))
stopifnot(length(ids) <= 40, all(c("ssh_status", "cpu_temp_max_c", "power_w",
  "memory_pct", "gpu_temp", "filesystem_used_pct", "sel_count") %in% ids),
  !"disk_health" %in% ids, !"interface_state" %in% ids)
cat("OK\n")

cat("rule name is not fillable: ")
editor_markup <- as.character(cops_rule_editor_modal())
stopifnot(grepl('id="rule_name_preview"', editor_markup, fixed = TRUE),
          !grepl('id="rule_name"', editor_markup, fixed = TRUE),
          grepl("Generated name, description, and the mail as recipients would see it.",
                editor_markup, fixed = TRUE))
cat("OK\n")

cat("operators match metric type: ")
numeric_ops <- unname(cops_rule_operator_choices("cpu_pct"))
ssh_ops <- unname(cops_rule_operator_choices("ssh_status"))
slurm_ops <- unname(cops_rule_operator_choices("slurm_state"))
stopifnot(">=" %in% numeric_ops, !"equals" %in% numeric_ops,
          "becomes_unavailable" %in% ssh_ops,
          !"becomes_unavailable" %in% slurm_ops,
          "equals" %in% slurm_ops)
cat("OK\n")

cat("email valid: ")
stopifnot(cops_email_valid("admin@case.edu"))
stopifnot(!cops_email_valid("not-an-email"))
stopifnot(!cops_email_valid(""))
cat("OK\n")

cat("rule recipients validation: ")
old <- COPS_NOTIFICATION_CFG
COPS_NOTIFICATION_CFG$groups$hardware$enabled <- TRUE
COPS_NOTIFICATION_CFG$groups$hardware$recipients <- list("ok@example.com", "bad@", "also-bad")
res <- suppressWarnings(cops_rule_recipients(list(recipient_group = "hardware"), validate = TRUE))
COPS_NOTIFICATION_CFG <<- old
stopifnot("ok@example.com" %in% res$recipients, length(res$invalid) == 2)
cat("OK\n")

cat("\nrule suggested name + email validation tests: OK\n")
