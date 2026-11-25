#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

node <- list(
  node = "node01", cluster = "test", profile = "gpu", power = "on", has_gpu = FALSE,
  location = list(rack = "KH01", rack_unit = 10L), health = list(state = "HEALTHY"),
  ssh = list(status = "reachable", collected_at = "2026-08-31T08:00:00Z"),
  bmc = list(status = "ok", power_state = "on", collected_at = "2026-08-31T08:00:00Z",
             inlet_temp_c = list(status = "not_collected"),
             cpu_temp_max_c = list(status = "not_collected"),
             power_w = list(status = "not_collected")),
  os = list(cpu_pct = list(status = "not_collected"), memory_pct = list(status = "not_collected"),
            memory_total_mb = list(status = "not_collected"), memory_available_mb = list(status = "not_collected"),
            ncpu = list(status = "not_collected"), load_1 = list(status = "not_collected"),
            load_5 = list(status = "not_collected"), load_15 = list(status = "not_collected")),
  slurm = list(status = "ok", state = "IDLE", state_base = "IDLE", state_flags = list(),
               partitions = "test", active_jobs = 0L, users = list(), collected_at = "2026-08-31T08:00:00Z"),
  gpu = list(status = "not_applicable", devices = list()), hardware = list(), jobs = list(),
  services = list(status = "COLLECTED", services = list(
    list(service_name = "slurmd.service", load_state = "loaded", active_state = "active",
         sub_state = "running", unit_file_state = "enabled", result = "success",
         normalized_state = "RUNNING"))),
  sources = list(ipmi = list(state = "collected"),
                 ssh = list(state = "collected", collected_at = "2026-08-31T08:00:00Z"),
                 slurm = list(state = "collected"))
)

drawer <- as.character(cops_node_drawer(node))
expect(grepl("cops-node-workspace", drawer, fixed = TRUE) &&
       grepl("NODE OPERATIONS WORKSPACE", drawer, fixed = TRUE),
       "node drawer must use the redesigned operations workspace hero")
expect(grepl("History", drawer, fixed = TRUE) && grepl("node_history_range", drawer, fixed = TRUE) &&
       !grepl("node_history_metric", drawer, fixed = TRUE),
       "active node drawers must show a shared-window dashboard without a metric dropdown")
expect(!grepl("RESTORE COPS SNAPSHOT", drawer, fixed = TRUE),
       "the Time Machine action must no longer live in the node history tab")
expect(grepl("Services", drawer, fixed = TRUE) && grepl("slurmd.service", drawer, fixed = TRUE) &&
       grepl("Read-only service inventory", drawer, fixed = TRUE),
       "node drawer must expose discovered systemd services as a read-only tab")
expect(grepl('aria-label="Node service inventory', drawer, fixed = TRUE) &&
       grepl('tabindex="0"', drawer, fixed = TRUE) &&
       grepl('role="region"', drawer, fixed = TRUE),
       "wide node service inventory must be keyboard- and screen-reader reachable")

history <- data.frame(observed_epoch = c(1, 2, 3), cpu_pct = c(10, 45, 30))
chart <- as.character(cops_history_chart_svg(history, "cpu_pct"))
expect(grepl("cops-history-line", chart, fixed = TRUE) && grepl("LATEST", chart, fixed = TRUE),
       "live node history must render a labeled SVG trend")
dashboard_history <- data.frame(
  observed_epoch = c(1, 2, 3), cpu_pct = c(10, 45, 30),
  memory_pct = c(20, 22, 24), power_w = c(200, 240, 220), gpu_util_pct = NA_real_)
dashboard <- as.character(cops_history_dashboard_ui(dashboard_history))
expect(grepl("cops-node-history-dashboard", dashboard, fixed = TRUE) &&
       grepl("CPU usage", dashboard, fixed = TRUE) &&
       grepl("Memory usage", dashboard, fixed = TRUE) &&
       grepl("Server power", dashboard, fixed = TRUE) &&
       grepl("GPU utilization", dashboard, fixed = TRUE) &&
       lengths(regmatches(dashboard, gregexpr("cops-node-history-chart-card", dashboard,
                                               fixed = TRUE))) == 10L,
       "live history dashboard must replace all ten dropdown metrics with compact cards")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
css <- paste(readLines("www/node-drawer.css", warn = FALSE), collapse = "\n")
sources <- paste(readLines("R/app_sources.R", warn = FALSE), collapse = "\n")
expect(grepl("time_machine_banner", app, fixed = TRUE) && grepl("time_machine_return_live", app, fixed = TRUE) &&
       grepl("time_machine_dropdown", app, fixed = TRUE) && grepl("node_restore_request", app, fixed = TRUE),
       "historical mode must be globally visible, reversible, and selectable from the app bar")
expect(grepl("snapshot_time_machine_activate", app, fixed = TRUE),
       "Time Machine activation must be audit logged")
expect(grepl('"R/snapshot_history.R"', sources, fixed = TRUE) &&
       grepl('"R/node_history_ui.R"', sources, fixed = TRUE),
       "history modules must load in application source order")
expect(grepl("var(--cops-ds-surface)", css, fixed = TRUE) &&
       grepl("cops-node-time-machine-grid", css, fixed = TRUE) &&
       grepl("cops-node-history-dashboard", css, fixed = TRUE),
       "node drawer styling must use theme-aware design tokens and responsive layout")

# RU editor regression: cluster is agent-populated (derived, never a file
# field) — the edit save path must not reference a `new_cluster` value and
# the modal must not offer a dead cluster picker (it crashed the save
# notification with "object 'new_cluster' not found").
expect(!grepl("new_cluster", app, fixed = TRUE),
       "edit_ru_save must not reference new_cluster — no such binding")
node_ui_src <- paste(readLines("R/node_ui.R", warn = FALSE), collapse = "\n")
expect(!grepl("edit_ru_cluster", app, fixed = TRUE) &&
       !grepl("edit_ru_cluster", node_ui_src, fixed = TRUE) &&
       !grepl("commission_cluster", app, fixed = TRUE) &&
       !grepl("commission_cluster", node_ui_src, fixed = TRUE),
       "dead cluster pickers must be gone — cluster is agent-reported")

# Cluster-summary UI consumes the transport helper's already-unwrapped data.
# Clone the actual renderer into scoped dependencies; never replace globals or
# contact an Agent from this unit fixture.
cluster_environment <- new.env(parent = environment(cops_tab_cluster_summary))
cluster_calls <- character()
cluster_payloads <- list(
  "/api/v1/slurm/cluster_name" = list(cluster_name = "summary-contract-cluster"),
  "/api/v1/slurm/health" = list(status = "ok", version = "24.11.5"),
  "/api/v1/slurm/jobs" = list(jobs = list(list(state = "RUNNING"),
                                       list(state = "RUNNING"), list(state = "PENDING"))),
  "/api/v1/slurm/nodes" = list(nodes = list(list(name = "node-a"), list(name = "node-b"))),
  "/api/v1/slurm/partitions" = list(partitions = list(list(name = "contract-main", state = "up"))))
cluster_environment$cops_agent_tls <- function(asset) list(ca = NULL, cert = NULL, key = NULL)
cluster_environment$cops_agent_url <- function(asset, path) path
cluster_environment$cops_curl_get_json <- function(url, ...) {
  cluster_calls <<- c(cluster_calls, url)
  list(ok = TRUE, output = cluster_payloads[[url]])
}
cluster_renderer <- cops_tab_cluster_summary
environment(cluster_renderer) <- cluster_environment
summary_html <- as.character(cluster_renderer(node, list(asset = list(asset_id = "fixture-summary"))))
expect(identical(cluster_calls, names(cluster_payloads)),
       "Cluster summary must read all five existing Agent endpoints exactly once")
expect(all(vapply(c("summary-contract-cluster", "24.11.5", "RUNNING: 2", "PENDING: 1",
                    "contract-main"), grepl, logical(1), x = summary_html, fixed = TRUE)) &&
       !grepl("Cluster summary unavailable", summary_html, fixed = TRUE),
       "Cluster summary must retain the already-unwrapped real transport data")
cluster_payloads[["/api/v1/slurm/jobs"]] <- list(jobs = list())
empty_summary <- as.character(cluster_renderer(node, list(asset = list(asset_id = "fixture-summary"))))
expect(grepl("No jobs reported.", empty_summary, fixed = TRUE),
       "A genuine empty job list must remain distinct from unavailable Agent data")
cluster_environment$cops_curl_get_json <- function(url, ...) list(ok = FALSE, output = "unreachable")
unavailable_summary <- as.character(cluster_renderer(node, list(asset = list(asset_id = "fixture-summary"))))
expect(grepl("Cluster summary unavailable", unavailable_summary, fixed = TRUE),
       "Transport failure must preserve the existing unavailable state")
expect(grepl("No agent registered for this node.",
             as.character(cluster_renderer(node)), fixed = TRUE),
       "Missing Agent identity must preserve the existing separate empty state")

cat("node drawer workspace UI tests: OK\n")
