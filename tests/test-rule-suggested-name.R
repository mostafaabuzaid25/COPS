# tests/test-rule-suggested-name.R — Regression tests for rule name prefill
# and notification email validation.

source("R/utils.R")
source("R/site.R")
source("R/notification_config.R")
source("R/metric_registry.R")
source("R/rule_engine.R")

cat("suggested name basic: ")
r <- list(metric = "cpu_temp_max_c", operator = ">=", threshold = "85",
          threshold2 = "", scope_type = "all", scope_value = "")
n <- cops_rule_suggested_name(r)
stopifnot(grepl("CPU Temperature", n), grepl(">= 85", n), grepl("\\(all\\)", n))
cat("OK\n")

cat("generated name detection: ")
generated <- list(name = "GPU Temperature (max) > 85 (all)", metric = "gpu_temp")
custom <- list(name = "GPU burn-in warning", metric = "gpu_temp")
stopifnot(cops_rule_name_is_generated(generated), !cops_rule_name_is_generated(custom))
cat("OK\n")

cat("suggested name scope cluster: ")
r <- list(metric = "bmc_status", operator = "becomes_unavailable",
          threshold = "", threshold2 = "", scope_type = "cluster",
          scope_value = "pioneer")
n <- cops_rule_suggested_name(r)
stopifnot(grepl("BMC Status becomes_unavailable", n), grepl("cluster: pioneer", n))
cat("OK\n")

cat("suggested name between: ")
r <- list(metric = "gpu_temp", operator = "between", threshold = "70",
          threshold2 = "85", scope_type = "all", scope_value = "")
n <- cops_rule_suggested_name(r)
stopifnot(grepl("70 - 85", n))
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
