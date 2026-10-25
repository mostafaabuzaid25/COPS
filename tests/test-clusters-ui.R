#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

expect(!cops_cluster_attention("IDLE", "IDLE", "—"),
       "idle nodes must remain ready")
expect(!cops_cluster_attention("ALLOCATED", "ALLOCATED", "—"),
       "allocated nodes must remain ready")
expect(cops_cluster_attention("IDLE+DRAIN", "IDLE", "DRAIN"),
       "drained nodes must need attention")
expect(cops_cluster_attention("DOWN", "DOWN", "NOT_RESPONDING"),
       "down nodes must need attention")

capacity <- cops_cluster_capacity(data.frame(
  .CPUAllocated = c(20, 30), .CPUTotal = c(40, 60),
  .MemoryAllocatedMB = c(512, 512), .MemoryTotalMB = c(1024, 1024),
  .GPUAllocated = c(2, 1), .GPUTotal = c(4, 4), check.names = FALSE
))
expect(identical(capacity$cpu_percent, 50),
       "cluster CPU allocation must aggregate live scheduler capacity")
expect(identical(capacity$memory_percent, 50),
       "cluster memory allocation must aggregate live scheduler capacity")
expect(identical(capacity$gpu_percent, 37.5),
       "cluster GPU allocation must aggregate live scheduler capacity")

link <- cops_cluster_node_link("node01")
expect(grepl("cops-cluster-node-link", link, fixed = TRUE),
       "cluster node links must use the designed control")
expect(grepl("node_click", link, fixed = TRUE),
       "cluster node links must open the existing node drawer")

workspace <- as.character(cops_clusters_workspace_ui())
expect(grepl("cops-clusters-workspace", workspace, fixed = TRUE),
       "clusters page must use the unified workspace")
expect(grepl("slurm_cluster_filter", workspace, fixed = TRUE),
       "combined page must preserve cluster filtering")
expect(grepl("slurm_state_filter", workspace, fixed = TRUE),
       "combined page must add scheduler-state filtering")
expect(grepl("slurm_table", workspace, fixed = TRUE) && grepl("jobs_table", workspace, fixed = TRUE),
       "node and job tables must share the Clusters workspace")
expect(!grepl("clusters_refresh_btn", workspace, fixed = TRUE),
       "Slurm-triggered refresh buttons were removed; collection is background-only")
expect(grepl("clusters_refresh_status", workspace, fixed = TRUE),
       "the workspace must still surface the snapshot/collection status")

cards <- list(
  list(name = "Pioneer", head = "hpcmaster1", color = "#2563eb",
       nodes = 200L, ready = 198L, attention = 2L, jobs = 14L, users = 5L),
  list(name = "Markov", head = "wmaster", color = "#16a34a",
       nodes = 80L, ready = 80L, attention = 0L, jobs = 3L, users = 2L)
)
card_html <- as.character(cops_cluster_cards_ui(cards, "Pioneer"))
expect(grepl("is-selected", card_html, fixed = TRUE),
       "the selected cluster card must be visually persistent")
expect(grepl("clusters_card_select", card_html, fixed = TRUE),
       "cluster cards must coordinate the shared filter")
expect(grepl("2 attention", card_html, fixed = TRUE),
       "cluster cards must surface scheduler attention counts")
expect(grepl("CPU use", card_html, fixed = TRUE) && grepl("GPU use", card_html, fixed = TRUE),
       "cluster cards must reserve compact CPU and GPU live-capacity metrics")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
sources <- paste(readLines("R/app_sources.R", warn = FALSE), collapse = "\n")
css <- paste(readLines("www/clusters.css", warn = FALSE), collapse = "\n")
expect(grepl("cops_clusters_workspace_ui()", app, fixed = TRUE),
       "the main Clusters tab must render the combined workspace")
expect(!grepl('tabPanel("Jobs"', app, fixed = TRUE),
       "the separate Jobs navigation tab must be removed")
expect(grepl("jobs_all_frame", app, fixed = TRUE) &&
       grepl('frame$Cluster == selected', app, fixed = TRUE),
       "job placements must follow the shared cluster selection")
expect(grepl('"R/clusters_ui.R"', sources, fixed = TRUE),
       "the cluster workspace module must load in source order")
cache_src <- paste(readLines("R/cache.R", warn = FALSE), collapse = "\n")
expect(grepl("clusters.css?v=", app, fixed = TRUE) ||
       grepl('"clusters.css"', cache_src, fixed = TRUE),
       "the theme-aware cluster stylesheet must load with cache busting (deferred manifest ok)")
expect(grepl("var(--cops-surface)", css, fixed = TRUE) &&
       grepl("cops-cluster-card-grid", css, fixed = TRUE),
       "cluster styling must use theme tokens and responsive cards")
expect(grepl("#clusters_kpis", css, fixed = TRUE) &&
       grepl("grid-template-columns: repeat(6", css, fixed = TRUE),
       "the Shiny KPI output wrapper must use the full-width responsive grid")
expect(grepl('cops_ds_kpi("CPU allocation"', app, fixed = TRUE) &&
       grepl('cops_ds_kpi("Memory allocation"', app, fixed = TRUE) &&
       grepl('cops_ds_kpi("GPU allocation"', app, fixed = TRUE),
       "the live cluster scorecard must include CPU, memory, and GPU allocation")

cat("combined clusters and jobs UI tests: OK\n")
