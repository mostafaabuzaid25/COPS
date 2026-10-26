#!/usr/bin/env Rscript

# Regression tests for the small, testable helpers in R/node_ui.R that support
# the node drawer and PSU power cap feature.

suppressPackageStartupMessages(library(shiny))
# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!isTRUE(all.equal(actual, expected))) stop(message, ": got ", deparse(actual),
                                                 ", expected ", deparse(expected), call. = FALSE)
}

# ---------------------------------------------------------------------------
# cops_slurm_applicable
# ---------------------------------------------------------------------------

old_cops_load_clusters <- if (exists("cops_load_clusters")) cops_load_clusters else NULL
assign("cops_load_clusters", function() {
  list(clusters = list(
    list(name = "alpha", kind = "slurm"),
    list(name = "beta",  kind = "hardware"),
    list(name = "gamma")  # no kind -> defaults to slurm
  ))
}, envir = .GlobalEnv)
on.exit(if (!is.null(old_cops_load_clusters)) {
  assign("cops_load_clusters", old_cops_load_clusters, envir = .GlobalEnv)
}, add = TRUE)

expect_equal(cops_slurm_applicable(list(cluster = "alpha")), TRUE,
             "cluster with kind=slurm is Slurm-applicable")
expect_equal(cops_slurm_applicable(list(cluster = "ALPHA")), TRUE,
             "cluster matching is case-insensitive")
expect_equal(cops_slurm_applicable(list(cluster = "beta")), FALSE,
             "cluster with kind=hardware is not Slurm-applicable")
expect_equal(cops_slurm_applicable(list(cluster = "gamma")), TRUE,
             "cluster with missing kind defaults to slurm")
expect_equal(cops_slurm_applicable(list(cluster = "unknown")), FALSE,
             "unknown cluster is not Slurm-applicable")
expect_equal(cops_slurm_applicable(list()), FALSE,
             "node with no cluster is not Slurm-applicable")
expect_equal(cops_slurm_applicable(list(cluster = "")), FALSE,
             "empty cluster is not Slurm-applicable")

# ---------------------------------------------------------------------------
# cops_bmc_power_cap
# ---------------------------------------------------------------------------

expect_equal(cops_bmc_power_cap(list()), NA_real_,
             "empty bmc returns NA")
expect_equal(cops_bmc_power_cap(list(sdr = list(raw = ""))), NA_real_,
             "empty sdr raw returns NA")
expect_equal(cops_bmc_power_cap(list(sdr = list())), NA_real_,
             "missing sdr$raw returns NA")

dgx_sdr <- paste(
  "TEMP_PSU0        | 29 degrees C      | ok",
  "TEMP_PSU1        | 31 degrees C      | ok",
  "PWR_PSU0         | 390 Watts         | ok",
  "PWR_PSU1         | 0 Watts           | cr",
  "STATUS_PSU0      | 0x00              | ok",
  "STATUS_PSU1      | 0x00              | ok",
  sep = "\n")
expect_equal(cops_bmc_power_cap(list(sdr = list(raw = dgx_sdr))), 390,
             "DGX SDR returns the summed PSU wattage")

dell_one_sdr <- paste(
  "Current 1        | 3.60 Amps         | ok",
  "Voltage 1        | 208 Volts         | ok",
  sep = "\n")
expect_equal(cops_bmc_power_cap(list(sdr = list(raw = dell_one_sdr))), NA_real_,
             "single current/voltage rail without psu marker returns NA")
one_w <- round(3.6 * 208, 1)
actual_one <- cops_bmc_power_cap(list(sdr = list(raw = dell_one_sdr, has_psu = TRUE)))
expect_equal(round(actual_one, 1), one_w,
             "single current/voltage rail with has_psu flag returns computed watts")

# Typed FreeIPMI OOB path — FRU nameplate ratings drive the cap.
rdnt_units <- list(
  list(rated_w = 1500, model = "DELL PWR SPLY,1500W,RDNT,DELTA"),
  list(rated_w = 1500, model = "DELL PWR SPLY,1500W,RDNT,DELTA"))
expect_equal(cops_bmc_power_cap(list(psu = list(units = rdnt_units))), 1500,
             "redundant RDNT units cap at max single rating, not the sum")
plain_units <- list(
  list(rated_w = 1500, model = "PWR SPLY,1500W,DELTA"),
  list(rated_w = 1500, model = "PWR SPLY,1500W,DELTA"))
expect_equal(cops_bmc_power_cap(list(psu = list(units = plain_units))), 3000,
             "non-redundant units cap at summed rating")
no_rated <- list(list(rated_w = NULL, power_w = 200, model = ""),
                 list(rated_w = NULL, power_w = 210, model = ""))
expect_equal(cops_bmc_power_cap(list(psu = list(units = no_rated))), 410,
             "unrated units fall back to summed measured watts")

dell_two_sdr <- paste(
  "Current 1        | 3.60 Amps         | ok",
  "Current 2        | 3.80 Amps         | ok",
  "Voltage 1        | 208 Volts         | ok",
  "Voltage 2        | 208 Volts         | ok",
  sep = "\n")
expected_two <- round(c(3.6 * 208, 3.8 * 208), 1)
actual_two <- cops_bmc_power_cap(list(sdr = list(raw = dell_two_sdr)))
expect_equal(round(actual_two, 1), sum(expected_two),
             "two current/voltage rails are summed")

no_psu_sdr <- paste(
  "Inlet Temp       | 22 degrees C      | ok",
  "CPU Temp         | 55 degrees C      | ok",
  sep = "\n")
expect_equal(cops_bmc_power_cap(list(sdr = list(raw = no_psu_sdr))), NA_real_,
             "SDR with no PSU sensors returns NA")

cat("node UI helper tests: OK\n")
