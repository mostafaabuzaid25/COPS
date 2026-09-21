#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

server_slot <- function(device, height = 1L, ru = 42L) list(
  device = device, kind = "server", is_origin = TRUE,
  is_server = TRUE, height = height, ru = ru
)
infra_slot <- function(device, ru = 40L) list(
  device = device, kind = "switch", is_origin = TRUE,
  is_server = FALSE, height = 1L, ru = ru
)

fixture <- list(
  racks = list(
    KH01 = list(
      rack = "KH01", height = 42L, free_units = 38L,
      power_w = 1200, power_servers_reporting = 1L, power_servers_missing = 1L,
      pdu_slots = list(list(amps = "60", voltage = "240", phase = "3")),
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
expect(abs(cops_rack_pdu_capacity_w(fixture$racks$KH01) - (60 * 240 * sqrt(3))) < 0.01,
       "rack header power scale must use complete configured PDU ratings")
rack_markup <- as.character(cops_render_rack(fixture$racks$KH01, fixture$nodes, "overview"))
expect(grepl("cops-rack-power-summary", rack_markup, fixed = TRUE) &&
       grepl("1.20 kW", rack_markup, fixed = TRUE) &&
       grepl('role="progressbar"', rack_markup, fixed = TRUE) &&
       !grepl("cops-rack-info-btn", rack_markup, fixed = TRUE) &&
       !grepl("cops-rack-meta", rack_markup, fixed = TRUE),
       "rack power must be visible beside the rack name without a hover control")

# --- R25 rack power aggregation regression ----------------------------------
# The P8 snapshot reader prefers all.rds, which keeps NA_real_/NaN/Inf alive
# where the JSON path serialized them to null.  The old is.numeric() gate in
# cops_merge_local_racks let those through and summed the rack total into NA
# (header showed "DRAW —", summary "NA kW" — power disappeared).  Every
# non-finite or non-ok reading must now count as MISSING via the shared
# cops_rack_power_aggregate() helper — the same path /api/v1/racks uses.
mreg_csv <- tempfile(fileext = ".csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "pw01,RA,10,1,cpu,,,",
             "pw02,RA,9,1,cpu,,,",
             "pw03,RA,8,2,cpu,,,",
             "pw04,RA,6,1,cpu,,,",
             "pw05,RA,3,1,cpu,,,",
             "pw06,RA,2,1,cpu,,,",
             "sw01,RA,4,1,network,,,"), mreg_csv)
mreg_layout <- cops_load_local_racks(mreg_csv)
expect(isTRUE(mreg_layout$configured), "power regression layout must load")
mreg_nodes <- list(
  pw01 = list(bmc = list(power_state = "on",
                power_w = list(value = 400, status = "ok", unit = "W"))),
  pw02 = list(bmc = list(power_state = "on", power_w = NA_real_)),
  pw03 = list(bmc = list(power_state = "on", power_w = 300)),
  pw04 = list(bmc = list(power_state = "on",
                power_w = list(value = NULL, status = "not_collected"))),
  pw06 = list(bmc = list(power_state = "on",
                power_w = list(value = Inf, status = "ok"))))
mreg <- cops_merge_local_racks(list(nodes = mreg_nodes), mreg_layout)
mr <- mreg$racks$RA
expect(identical(mr$power_w, 700),
       "rack total = 400 (ok envelope) + 300 (plain numeric multi-U once)")
expect(identical(mr$power_servers_reporting, 2),
       "only finite ok-status readings report")
expect(identical(mr$power_servers_missing, 4),
       "NA, not_collected envelope, Inf, and missing node all count missing")
mr_html <- as.character(cops_rack_power_header_ui(mr))
expect(grepl("0.70 kW", mr_html, fixed = TRUE) &&
       grepl("2/6", mr_html, fixed = TRUE),
       "header shows real draw + coverage instead of DRAW — or NA kW")
# A rack where NOTHING reports emits NULL/NA-safe fields, not 0 or NA kW.
mreg_nodes_none <- list(
  pw01 = list(bmc = list(power_state = "on", power_w = NA_real_)),
  pw03 = list(bmc = list(power_state = "on", power_w = NaN)))
mreg_none <- cops_merge_local_racks(list(nodes = mreg_nodes_none),
                                    mreg_layout)
expect(is.null(mreg_none$racks$RA$power_w),
       "no valid readings -> NULL draw, never 0 W")
expect(grepl("DRAW", as.character(cops_rack_power_header_ui(mreg_none$racks$RA)),
             fixed = TRUE),
       "header degrades to DRAW — rather than NA kW or 0.00 kW")
expect(!grepl("NA kW", as.character(cops_rack_summary_text(mreg_none$racks$RA)),
              fixed = TRUE),
       "summary never prints NA kW")
unlink(mreg_csv)

# Scoped viewers: the capability filter intentionally withholds the rack
# draw total, but the generation marker MUST survive the scope so the P8
# read-cache key (rack_summary|<gen>) still rotates on every publish.
scoped <- cops_filter_snapshot_for_capabilities(
  modifyList(fixture, list(generation_id = "gen-scope-1")),
  c("cluster:pioneer:view"))
expect(identical(cops_or_dash(scoped$generation_id, ""), "gen-scope-1") &&
       identical(cops_or_dash(scoped$meta$generation_id, ""), "gen-scope-1"),
       "scoped snapshot must keep generation_id for read-cache keys")

# Scheduler labels must use the canonical node observation when an older or
# transitional snapshot lacks the derived modes$slurm wrapper.  A valid state
# must not disappear from the Rack Scheduler view during cache transitions.
canonical_slurm_node <- list(
  cluster = "CLUSTER1",
  bmc = list(power_state = "on"),
  slurm = list(state = "ALLOCATED", status = "ok", source_state = "collected",
               collected_at = "2026-09-01T20:00:00Z"),
  sources = list(slurm = list(state = "collected")),
  modes = list()
)
canonical_slurm_html <- as.character(cops_render_slot(
  server_slot("scheduler-node"), list(`scheduler-node` = canonical_slurm_node),
  "slurm", "KH01"
))
expect(grepl(">ALC<", canonical_slurm_html, fixed = TRUE),
       "rack scheduler view must fall back to a current canonical Slurm state")

missing_slurm_node <- canonical_slurm_node
missing_slurm_node$slurm <- list(state = "UNKNOWN", status = "missing",
                                 source_state = "missing")
missing_slurm_node$sources$slurm$state <- "missing"
missing_slurm_html <- as.character(cops_render_slot(
  server_slot("missing-node"), list(`missing-node` = missing_slurm_node),
  "slurm", "KH01"
))
expect(!grepl(">UNK<", missing_slurm_html, fixed = TRUE),
       "rack scheduler view must not invent a state from missing Slurm evidence")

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
         grepl(sprintf('value="%s"', size), workspace, fixed = TRUE), logical(1))) &&
       grepl("Balanced in 2 rows", workspace, fixed = TRUE),
       "rack layout must offer 2/4/6/8 page sizes and no row toggle")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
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
expect(grepl('rack_page_size <- reactiveVal(8L)', app, fixed = TRUE) &&
       grepl('c(2L, 4L, 6L, 8L)', app, fixed = TRUE) &&
       grepl('rows <- min(2L, per_page)', app, fixed = TRUE) &&
       grepl("cops-rack-view-balanced", app, fixed = TRUE) &&
       grepl("minmax(380px, 450px)", app, fixed = TRUE) &&
       grepl("min-width: 380px", css, fixed = TRUE) &&
       grepl("max-width: 450px", css, fixed = TRUE),
       "rack cards must default to eight and balance every supported page size across two rows")
expect(grepl(".cops-rack-grid .cops-slot-hostname", base_css, fixed = TRUE) &&
       grepl("text-overflow: clip", base_css, fixed = TRUE),
       "rack hostnames must use the non-truncating label style")
expect(grepl("cops-rack-power-track", base_css, fixed = TRUE) &&
       !grepl("cops-rack-info-btn", base_css, fixed = TRUE),
       "rack header must use the visible draw bar and remove the legacy info hover")
expect(grepl("cops-rack-keybar", app, fixed = TRUE) &&
       grepl("cops-rack-key-card", app, fixed = TRUE) &&
       grepl(".cops-rack-keybar", css, fixed = TRUE) &&
       grepl(".cops-overview-key-item", css, fixed = TRUE),
       "rack legends must use the compact responsive key-card layout")
overview_key <- as.character(cops_render_legend("overview"))
expect(grepl("cops-overview-key-item", overview_key, fixed = TRUE) &&
       all(vapply(c("Node", "ON / OFF", "Power W", "Scheduler", "CPU", "GPU", "Cluster"),
                  function(label) grepl(label, overview_key, fixed = TRUE), logical(1))),
       "the overview key must expose each displayed label as a readable chip")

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
expect(grepl(">OFF<", long_html, fixed = TRUE) &&
       grepl("UNASSIGNED", long_html, fixed = TRUE),
       "an inventory server without evidence must show OFF and UNASSIGNED")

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
         sprintf("%s rack mode must show only its selected metric", mode))
}
alive_look <- cops_slot_appearance(list(status = "missing", label = ""), "slurm",
                                   bmc_failed_but_alive)
expect(!identical(alive_look$text, "OFF"),
       "BMC failure with positive SSH evidence must not be mislabeled OFF")

overview_node <- list(
  cluster = "unassigned",
  bmc = list(power_state = "on", status = "ok"), ssh = list(status = "reachable"),
  slurm = list(state = "IDLE", source_state = "collected"),
  modes = list(
    power = list(value = 151, status = "ok", label = "151 W"),
    slurm = list(value = NULL, status = "ok", label = "IDLE"),
    cpu = list(value = 17, status = "ok", label = "17 %"),
    gpu = list(value = 42, status = "ok", label = "42 %")))
overview <- cops_overview_badges(overview_node)
expect(identical(vapply(overview$badges, `[[`, character(1), "text"),
                       c("ON", "151W", "IDL", "CPU 17 %", "GPU 42 %")),
       "overview must contain ON/OFF, compact watts, scheduler state, CPU, and GPU")
missing_metric <- cops_slot_appearance(list(status = "failed", label = "FAILED"),
                                       "cpu", overview_node)
expect(identical(missing_metric$text, ""),
       "unavailable selected metrics must not render missing or failure labels")

pdf_overview <- cops_pdf_overview_slot(overview_node, "unassigned")
expect(grepl("ON", pdf_overview$text, fixed = TRUE) &&
       grepl("151W", pdf_overview$text, fixed = TRUE) &&
       grepl("IDL", pdf_overview$text, fixed = TRUE) &&
       grepl("CPU 17 %", pdf_overview$text, fixed = TRUE) &&
       grepl("UNASSIGNED", pdf_overview$text, fixed = TRUE) &&
       !grepl("DRAW", pdf_overview$text, fixed = TRUE),
       "rack PDF overview must include ON/OFF, watts, scheduler state, CPU/GPU, and cluster")

expect(identical(COPS_PDF_RACKS_PER_PAGE, 8L) &&
       identical(COPS_PDF_GRID_COLS, 4L) &&
       identical(COPS_PDF_GRID_ROWS, 2L),
       "rack PDF must use eight cabinets in two balanced rows")
expect(identical(PAGE_W, 17) && identical(PAGE_H, 11),
       "rack PDF must use readable landscape tabloid dimensions")

pdf_fixture <- rep(list(fixture$racks$KH01), COPS_PDF_RACKS_PER_PAGE)
names(pdf_fixture) <- sprintf("KH%02d", 0:7)
for (pdf_theme in list(COPS_PDF_THEME_COLOR, COPS_PDF_THEME_BW)) {
  rendered_pdf <- tempfile(fileext = ".pdf")
  grDevices::pdf(rendered_pdf, width = PAGE_W, height = PAGE_H, paper = "special")
  cops_pdf_draw_page(pdf_fixture, 1L, 1L, fixture$nodes, "overview", pdf_theme)
  grDevices::dev.off()
  expect(file.exists(rendered_pdf) && file.info(rendered_pdf)$size > 1000,
         "rack PDF page renderer must produce a non-empty document")
  unlink(rendered_pdf)
}

cat("rack workspace UI tests: OK\n")
