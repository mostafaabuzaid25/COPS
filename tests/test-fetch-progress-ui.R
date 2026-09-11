#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
source("R/fetch_progress_ui.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

html <- as.character(cops_fetch_progress_shell_ui())
expect(grepl("cops-ds-spinner", html, fixed = TRUE), "fetch UI must show a spinner")
expect(grepl("cops_fetch_state", html, fixed = TRUE), "fetch UI must include a status label")
expect(grepl("cops-fetch-panel", html, fixed = TRUE), "fetch UI must use the fetch panel wrapper")
expect(!grepl("cops_fetch_progress_bar", html, fixed = TRUE), "legacy per-node progress rail must be removed")
expect(!grepl("cops_fetch_active_nodes", html, fixed = TRUE), "legacy active worker list must be removed")
expect(!grepl("cops_fetch_failed_nodes", html, fixed = TRUE), "legacy failed worker list must be removed")

cat("fetch progress UI tests: OK\n")
