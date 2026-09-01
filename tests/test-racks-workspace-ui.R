#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

server_slot <- function(device, height = 1L) list(
  device = device, kind = "server", is_origin = TRUE,
  is_server = TRUE, height = height
)
infra_slot <- function(device) list(
  device = device, kind = "switch", is_origin = TRUE,
  is_server = FALSE, height = 1L
)

fixture <- list(
  racks = list(
    KH01 = list(
      rack = "KH01", height = 42L, free_units = 38L,
      power_w = 1200, power_servers_reporting = 1L, power_servers_missing = 1L,
      slots = list(server_slot("node01", 2L), server_slot("node02"), infra_slot("sw01"))
    ),
    KH02 = list(
      rack = "KH02", height = 42L, free_units = 40L,
      power_w = 800, power_servers_reporting = 1L, power_servers_missing = 0L,
      slots = list(server_slot("node03", 2L))
    )
  ),
  nodes = list(
    node01 = list(bmc = list(power_state = "on"), slurm = list(active_jobs = 2)),
    node02 = list(bmc = list(power_state = "off"), slurm = list(active_jobs = 0)),
    node03 = list(bmc = list(power_state = "on"), slurm = list(active_jobs = 1))
  ),
  unracked = c("node04", "node05")
)

summary <- cops_rack_workspace_summary(fixture)
expect(identical(summary$racks, 2L), "rack scorecard must count physical racks")
expect(identical(summary$assets, 4L), "rack scorecard must count installed origin assets")
expect(identical(summary$servers, 3L), "rack scorecard must count installed servers")
expect(identical(summary$total_ru, 84L) && identical(summary$used_ru, 6L),
       "rack scorecard must calculate physical RU capacity")
expect(identical(summary$power_w, 2000), "rack scorecard must sum reporting rack power")
expect(abs(summary$power_coverage - (200 / 3)) < 0.001,
       "rack scorecard must disclose partial power coverage")
expect(identical(summary$powered_on, 2L) && identical(summary$powered_off, 1L),
       "rack scorecard must summarize live BMC power state")
expect(identical(summary$active_placements, 3L),
       "rack scorecard must total active placements on resolved rack nodes")

expect(identical(cops_rack_filtered_names(fixture, "kh02"), "KH02"),
       "rack search must match rack names")
expect(identical(cops_rack_filtered_names(fixture, "node02"), "KH01"),
       "rack search must match devices inside racks")

nav <- as.character(cops_rack_mode_nav_ui("overview"))
expect(grepl("Operations", nav, fixed = TRUE) &&
       grepl("Facilities", nav, fixed = TRUE) &&
       grepl("Utilization", nav, fixed = TRUE),
       "rack views must be grouped by operator task")
expect(grepl("mode_overview", nav, fixed = TRUE) && grepl("active", nav, fixed = TRUE),
       "overview must be the visibly active default rack view")

workspace <- as.character(cops_racks_workspace_ui())
for (id in c("racks_kpis", "mode_buttons", "rack_search", "rack_page_size",
             "rack_add_btn", "rack_remove_btn", "rack_pdf_btn", "rack_bw_pdf_btn",
             "rack_view_context", "rack_view")) {
  expect(grepl(id, workspace, fixed = TRUE), sprintf("rack workspace must preserve %s", id))
}
expect(!grepl("rack_rows", workspace, fixed = TRUE) &&
       all(vapply(c("2", "4", "6", "8"), function(size)
         grepl(sprintf('value="%s"', size), workspace, fixed = TRUE), logical(1))),
       "rack layout must use only the even page-size selector and no row toggle")

app <- paste(readLines("app.R", warn = FALSE), collapse = "\n")
sources <- paste(readLines("R/app_sources.R", warn = FALSE), collapse = "\n")
css <- paste(readLines("www/racks.css", warn = FALSE), collapse = "\n")
base_css <- paste(readLines("www/styles.css", warn = FALSE), collapse = "\n")
expect(grepl('tabPanel("RACKS", value = "Racks", cops_racks_workspace_ui())', app, fixed = TRUE),
       "the main Racks tab must render the physical operations workspace")
expect(grepl('source("R/racks_workspace_ui.R")', sources, fixed = TRUE),
       "the rack workspace module must load in explicit source order")
expect(grepl("racks.css?v=", app, fixed = TRUE),
       "the rack workspace stylesheet must load with cache busting")
expect(grepl("#racks_kpis", css, fixed = TRUE) && grepl("cops-rack-view-tab-groups", css, fixed = TRUE),
       "rack styling must cover the Shiny KPI wrapper and grouped view tabs")
expect(grepl("min_width <- if (overview) 500L else 360L", app, fixed = TRUE) &&
       grepl("min-width: 360px", css, fixed = TRUE) &&
       grepl("min-width: 500px", css, fixed = TRUE),
       "rack cards must reserve extra overview width for complete metric labels")
expect(grepl(".cops-rack-grid .cops-slot-hostname", base_css, fixed = TRUE) &&
       grepl("text-overflow: clip", base_css, fixed = TRUE),
       "rack hostnames must use the non-truncating label style")

long_name <- "comp-supercompute-023.domain"
long_slot <- list(
  ru = 24L, height = 1L, kind = "server", is_server = TRUE,
  device = long_name, cluster = "unassigned", node_class = "cpu"
)
long_html <- as.character(cops_render_slot(long_slot, list(), "overview", "KH09"))
expect(grepl(long_name, long_html, fixed = TRUE) &&
       grepl("cops-slot-hostname", long_html, fixed = TRUE) &&
       grepl(sprintf('title="%s"', long_name), long_html, fixed = TRUE),
       "rack slot markup must retain and visibly label the complete hostname")
expect(grepl("PWR OFF", long_html, fixed = TRUE),
       "an inventory server with no current telemetry must show PWR OFF in overview")

explicit_off <- list(
  power = "off", bmc = list(power_state = "off", status = "ok"),
  ssh = list(status = "not_attempted_powered_off"),
  slurm = list(state = "UNKNOWN", source_state = "missing"))
offline <- list(
  power = "bmc_unreachable", bmc = list(power_state = "bmc_unreachable", status = "failed"),
  ssh = list(status = "unreachable"),
  slurm = list(state = "DOWN+NOT_RESPONDING", source_state = "collected"))
bmc_failed_but_alive <- list(
  power = "bmc_unreachable", bmc = list(power_state = "bmc_unreachable", status = "failed"),
  ssh = list(status = "reachable"),
  slurm = list(state = "UNKNOWN", source_state = "missing"))

expect(identical(cops_rack_node_operating_state(explicit_off), "off"),
       "current BMC off is authoritative")
expect(identical(cops_rack_node_operating_state(offline), "offline"),
       "failed sources with no positive evidence classify as offline")
expect(identical(cops_rack_node_operating_state(bmc_failed_but_alive), "on"),
       "a failed BMC must not hide positive SSH evidence")
for (mode in setdiff(names(RACK_MODE_LABELS), "overview")) {
  off_look <- cops_slot_appearance(list(status = "ok", label = "HEALTHY"), mode, explicit_off)
  offline_look <- cops_slot_appearance(NULL, mode, offline)
  expected <- if (identical(mode, "power_state")) "OFF" else ""
  expect(identical(off_look$text, expected) && identical(offline_look$text, expected),
         sprintf("%s rack mode must not add unrelated availability labels", mode))
}
alive_look <- cops_slot_appearance(list(status = "missing", label = ""), "slurm",
                                   bmc_failed_but_alive)
expect(!identical(alive_look$text, "OFF"),
       "BMC failure with positive SSH evidence must not be mislabeled OFF")

overview_node <- list(
  bmc = list(power_state = "on", status = "ok"), ssh = list(status = "reachable"),
  slurm = list(state = "IDLE", source_state = "collected"),
  modes = list(
    power = list(value = 240, status = "ok", label = "240 W"),
    cpu = list(value = 17, status = "ok", label = "17 %"),
    gpu = list(value = 42, status = "ok", label = "42 %")))
overview <- cops_overview_badges(overview_node)
expect(identical(vapply(overview$badges, `[[`, character(1), "text"),
                       c("PWR ON", "DRAW 240 W", "CPU 17 %", "GPU 42 %")),
       "overview must contain power state, power draw, CPU, and GPU labels")
missing_metric <- cops_slot_appearance(list(status = "failed", label = "FAILED"),
                                       "cpu", overview_node)
expect(identical(missing_metric$text, ""),
       "unavailable selected metrics must not render missing or failure labels")

cat("rack workspace UI tests: OK\n")
