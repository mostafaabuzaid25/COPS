#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))

# Source exactly the documentation modules needed by this test. Do not source
# every R/*.R file alphabetically: the production app uses R/app_sources.R and
# a broad alphabetical source loop can hide missing runtime wiring.
source("R/docs_ui.R")
source("R/zz_docs_catalog_api_first.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

docs <- cops_docs_catalog()
ids <- vapply(docs, function(x) x$id, character(1))
expect("data-acquisition" %in% ids,
       "Documentation Center must expose the Data Acquisition & Command Execution guide")

collector <- docs[[which(ids == "collectors")[[1L]]]]
expect(grepl("HTTP node exporters", collector$summary, fixed = TRUE),
       "Collectors catalog summary must describe the API-first exporter path")

# The live Shiny app sources modules explicitly. Verify the catalog override is
# wired into that real source order; this is what the previous test missed.
app_sources_text <- paste(readLines("R/app_sources.R", warn = FALSE), collapse = "\n")
expect(grepl('source("R/zz_docs_catalog_api_first.R")', app_sources_text, fixed = TRUE),
       "R/app_sources.R must load the API-first Documentation Center catalog")

mmd <- list.files("docs/infographics", pattern = "[.]mmd$", recursive = TRUE,
                  full.names = TRUE)
expect(length(mmd) == 0L, "Mermaid .mmd files are not allowed in docs/infographics")

required <- file.path("docs", "infographics", c(
  "architecture-overview.svg", "architecture-stack.svg", "data-flow.svg",
  "collection-pipeline.svg", "collection-fanout.svg",
  "redfish-collector-path.svg", "slurm-collector-path.svg",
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
