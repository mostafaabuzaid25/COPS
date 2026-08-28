#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
COPS_CLUSTERS_CFG <- list(colors = list(hardware_graph = list()))
source("R/topology.R")
source("R/inventory.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

dgx_sdr <- paste(
  "TEMP_PSU0        | 29 degrees C      | ok",
  "TEMP_PSU1        | 31 degrees C      | ok",
  "PWR_PSU0         | 390 Watts         | ok",
  "PWR_PSU1         | 0 Watts           | cr",
  "STATUS_PSU0      | 0x00              | ok",
  "STATUS_PSU1      | 0x00              | ok",
  sep = "\n")
dgx <- cops_psu_info(dgx_sdr)
expect_equal(length(dgx), 2L, "DGX PSU count")
expect_equal(dgx[[1]]$power_w, 390, "DGX PSU watts")
expect_equal(dgx[[1]]$temperature_c, 29, "DGX PSU temperature")
expect_equal(dgx[[1]]$health, "ok", "DGX healthy PSU state")
expect_equal(dgx[[2]]$health, "critical", "DGX critical power sensor wins")
expect_equal(dgx[[2]]$state, "fault", "DGX zero-watt critical PSU is a fault")

dell_sdr <- paste(
  "Current 1        | 3.60 Amps         | ok",
  "Current 2        | 3.80 Amps         | ok",
  "Voltage 1        | 208 Volts         | ok",
  "Voltage 2        | 208 Volts         | ok",
  sep = "\n")
dell <- cops_psu_info(dell_sdr)
expect_equal(length(dell), 2L, "Dell PSU count")
expect_equal(round(dell[[1]]$power_w, 1), 748.8, "Dell PSU computed watts")

normalized <- cops_normalize_inventory(list(
  bmc = list(sdr = list(raw = dgx_sdr)),
  hardware = list(model = "DGXA100")))
expect_equal(length(normalized$psus), 2L, "normalized DGX uses live PSU sensors")
expect_equal(normalized$psus[[1]]$source, "bmc", "normalized DGX PSU provenance")

block <- as.character(cops_psu_block(0, 0, 150, 60, 1, 390, NA_real_,
                                    NA_real_, 29, "ok"))
expect(grepl("390W", block, fixed = TRUE), "PSU card displays live watts")
expect(grepl("29C", block, fixed = TRUE), "PSU card displays live temperature")

cat("topology PSU tests: OK\n")
