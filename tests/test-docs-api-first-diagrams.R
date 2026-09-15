#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))

# Source exactly the documentation modules needed by this test. Do not source
# every R/*.R file alphabetically: the production app uses R/app_sources.R and
# a broad alphabetical source loop can hide missing runtime wiring.
source("R/docs_ui.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

docs <- cops_docs_catalog()
ids <- vapply(docs, function(x) x$id, character(1))
expect("data-acquisition" %in% ids,
       "Documentation Center must expose the Data Acquisition & Command Execution guide")

collector <- docs[[which(ids == "collectors")[[1L]]]]
expect(grepl("Target Agent HTTP(S) collection", collector$summary, fixed = TRUE),
       "Collectors catalog summary must describe the API-first Target Agent path")

# There is exactly one catalog implementation: no source-order override file
# may shadow cops_docs_catalog().
app_sources_text <- paste(readLines("R/app_sources.R", warn = FALSE), collapse = "\n")
expect(!grepl("zz_docs_catalog", app_sources_text, fixed = TRUE),
       "R/app_sources.R must not load a shadowing docs catalog module")
expect(!file.exists("R/zz_docs_catalog_api_first.R"),
       "the docs catalog reconciliation lives in R/docs_ui.R, not an override file")

mmd <- list.files("docs/infographics", pattern = "[.]mmd$", recursive = TRUE,
                  full.names = TRUE)
expect(length(mmd) == 0L, "Mermaid .mmd files are not allowed in docs/infographics")

required <- file.path("docs", "infographics", c(
  "architecture-overview.svg", "architecture-stack.svg", "data-flow.svg",
  "collection-pipeline.svg", "collection-fanout.svg",
  "hardware-collector-path.svg", "slurm-collector-path.svg",
  "ssh-collector-path.svg", "gpu-monitoring.svg",
  "network-topology-data-flow.svg", "network-topology-flow.svg",
  "runtime-architecture.svg", "security-model.svg",
  "security-trust-boundaries.svg", "service-monitoring-flow.svg",
  "notification-pipeline.svg", "report-center.svg",
  "codebase-architecture.svg", "sequence-data-flow.svg",
  "sequence-gpu-collection.svg", "sequence-ipmi-collection.svg"
))
expect(all(file.exists(required)), "All API-first native SVG figures must exist")

app_text <- paste(readLines("app.R", warn = FALSE), collapse = "\n")
expect(grepl('addResourcePath("documentation-assets"', app_text, fixed = TRUE),
       "app.R must publish docs/infographics at /documentation-assets/")

docs_ui_text <- paste(readLines("R/docs_ui.R", warn = FALSE), collapse = "\n")
expect(grepl("/documentation-assets/", docs_ui_text, fixed = TRUE),
       "Documentation reader must rewrite infographic links to /documentation-assets/")

cat("API-first documentation/diagram checks passed\n")
