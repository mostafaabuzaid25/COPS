#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
source("R/fetch_progress_ui.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

html <- as.character(cops_fetch_progress_shell_ui())
expect(grepl("cops_fetch_progress_bar", html, fixed = TRUE), "stream shell must include progress rail")
expect(grepl("cops_fetch_active_nodes", html, fixed = TRUE), "stream shell must include active workers")
expect(grepl("cops_fetch_failed_nodes", html, fixed = TRUE), "stream shell must include failed workers")
expect(!grepl("Live event stream", html, fixed = TRUE), "event stream must be removed from the workspace")
expect(grepl("data-phase=\"scheduler\"", html), "stream shell must expose scheduler stage")
expect(grepl("cops-mark-animated.svg", html, fixed = TRUE),
       "stream shell must reuse the animated COPS splash mark")
expect(!grepl("cops-fetch-orbit", html, fixed = TRUE),
       "legacy radar loader must not remain in the stream shell")

javascript <- paste(readLines("www/fetch-progress.js", warn = FALSE), collapse = "\n")
stylesheet <- paste(readLines("www/fetch-progress.css", warn = FALSE), collapse = "\n")
expect(grepl("cops:fetch-progress", javascript, fixed = TRUE), "browser must consume streamed messages")
expect(grepl("replaceChildren", javascript, fixed = TRUE), "browser must update the existing shell in place")
expect(grepl("cops_fetch_splash_mark", javascript, fixed = TRUE),
       "each collection run must restart the splash animation")
expect(grepl("cops-fetch-failed-dot", javascript, fixed = TRUE),
       "failed workers must render with a red status circle")
expect(!grepl("cops_fetch_feed", javascript, fixed = TRUE),
       "browser renderer must not retain the event stream")
expect(grepl("transition: width", stylesheet, fixed = TRUE), "progress rail must animate without panel rebuilds")
expect(!grepl("#1e2430", stylesheet, fixed = TRUE), "stream UI must not hard-code the old dark panel")
expect(grepl("font-size: 1.18rem", stylesheet, fixed = TRUE),
       "stream UI heading must remain readable at dashboard scale")

cat("fetch progress UI tests: OK\n")
