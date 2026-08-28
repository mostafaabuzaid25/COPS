#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
source("R/fetch_progress_ui.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

html <- as.character(cops_fetch_progress_shell_ui())
expect(grepl("cops_fetch_progress_bar", html, fixed = TRUE), "stream shell must include progress rail")
expect(grepl("cops_fetch_active_nodes", html, fixed = TRUE), "stream shell must include active workers")
expect(grepl("cops_fetch_feed", html, fixed = TRUE), "stream shell must include event log")
expect(grepl("data-phase=\"scheduler\"", html), "stream shell must expose scheduler stage")

javascript <- paste(readLines("www/fetch-progress.js", warn = FALSE), collapse = "\n")
stylesheet <- paste(readLines("www/fetch-progress.css", warn = FALSE), collapse = "\n")
expect(grepl("cops:fetch-progress", javascript, fixed = TRUE), "browser must consume streamed messages")
expect(grepl("replaceChildren", javascript, fixed = TRUE), "browser must update the existing shell in place")
expect(grepl("transition: width", stylesheet, fixed = TRUE), "progress rail must animate without panel rebuilds")
expect(!grepl("#1e2430", stylesheet, fixed = TRUE), "stream UI must not hard-code the old dark panel")

cat("fetch progress UI tests: OK\n")
