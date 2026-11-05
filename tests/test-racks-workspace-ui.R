#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

# Rack-PDU bay config is deployment-owned state — pin it to an empty
# fixture so real config/rack_pdus.csv rows can't leak bound devices into
# the fixture scorecard (pdu_devices count as installed assets).
pdu_fixture <- tempfile("cops-rack-pdus-", fileext = ".csv")
writeLines('"rack","slot","device","amps","voltage","phase","feed","label"',
           pdu_fixture)
Sys.setenv(COPS_RACK_PDUS_FILE = pdu_fixture)
on.exit(unlink(pdu_fixture), add = TRUE)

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
  not_placed = c("node04", "node05")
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
       grepl('value="4" selected', workspace, fixed = TRUE) &&
       grepl("Balanced in one row", workspace, fixed = TRUE),
       "rack layout must offer 2/4/6/8 page sizes, default to 4, and no row toggle")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE),
               readLines("R/cache.R", warn = FALSE)), collapse = "\n")
sources <- paste(readLines("R/app_sources.R", warn = FALSE), collapse = "\n")
css <- paste(readLines("www/racks.css", warn = FALSE), collapse = "\n")
base_css <- paste(readLines("www/styles.css", warn = FALSE), collapse = "\n")
expect(grepl('tabPanel("Racks", value = "Racks", cops_racks_workspace_ui())', app, fixed = TRUE),
       "the main Racks tab must render the physical operations workspace")
expect(grepl('"R/racks_workspace_ui.R"', sources, fixed = TRUE),
       "the rack workspace module must load in explicit source order")
expect(grepl('"racks.css"', app, fixed = TRUE) &&
       grepl("cops_asset_version", app, fixed = TRUE),
       "the rack workspace stylesheet ships in the deferred manifest with a stable content fingerprint")
expect(grepl("#racks_kpis", css, fixed = TRUE) && grepl("cops-rack-view-tab-groups", css, fixed = TRUE),
       "rack styling must cover the Shiny KPI wrapper and grouped view tabs")
expect(grepl('rack_page_size <- reactiveVal(4L)', app, fixed = TRUE) &&
       grepl('c(2L, 4L, 6L, 8L)', app, fixed = TRUE) &&
       grepl('rows <- 1L', app, fixed = TRUE) &&
       grepl("cops-rack-view-balanced", app, fixed = TRUE) &&
       grepl("minmax(380px, 450px)", app, fixed = TRUE) &&
       grepl("min-width: 380px", css, fixed = TRUE) &&
       grepl("max-width: 450px", css, fixed = TRUE),
       "rack cards must default to four and lay out every supported page size in one balanced row")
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
       all(vapply(c("Node", "Healthy", "Agent action", "Agent offline", "Off",
                    "Unknown", "Power W", "Scheduler", "CPU", "GPU", "Cluster"),
                  function(label) grepl(label, overview_key, fixed = TRUE), logical(1))) &&
       grepl("cops-rack-agent-dot", overview_key, fixed = TRUE),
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
expect(grepl("cops-slot-nodata", long_html, fixed = TRUE) &&
       grepl("UNASSIGNED", long_html, fixed = TRUE),
       "an inventory server without evidence must dim the slot and show UNASSIGNED")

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
                       c("151W", "IDL", "17 %", "42 %")),
       "overview badges are bare metrics — the status dot carries power/agent state")
missing_metric <- cops_slot_appearance(list(status = "failed", label = "FAILED"),
                                       "cpu", overview_node)
expect(identical(missing_metric$text, ""),
       "unavailable selected metrics must not render missing or failure labels")

dot_html <- function(...) as.character(cops_overview_status_dot(...))
agent_states <- list(node1 = "healthy", node2 = "updating", node3 = "offline")
expect(grepl('class="cops-rack-agent-dot good"',
             dot_html("node1", overview_node, "on", agent_states), fixed = TRUE),
       "powered-on node with healthy agent shows green")
expect(grepl('class="cops-rack-agent-dot warn"',
             dot_html("node2", overview_node, "on", agent_states), fixed = TRUE),
       "agent action in progress shows yellow")
expect(grepl('class="cops-rack-agent-dot bad"',
             dot_html("node3", overview_node, "on", agent_states), fixed = TRUE) &&
       grepl('class="cops-rack-agent-dot bad"',
             dot_html("ghost", overview_node, "on", agent_states), fixed = TRUE),
       "offline or absent agent on a powered node shows red")
expect(grepl('class="cops-rack-agent-dot off"',
             dot_html("node1", explicit_off, "off", agent_states), fixed = TRUE),
       "powered-off node shows black regardless of agent state")
expect(grepl('class="cops-rack-agent-dot good"',
             dot_html("node1", offline, "offline", agent_states), fixed = TRUE),
       "live agent heartbeat proves the OS is up — wins over indeterminate power")
expect(grepl('class="cops-rack-agent-dot muted"',
             dot_html("ghost", offline, "offline", agent_states), fixed = TRUE),
       "indeterminate power with no agent signal shows muted, not red or black")

pdf_overview <- cops_pdf_overview_slot(overview_node, "unassigned")
expect(grepl("151W", pdf_overview$text, fixed = TRUE) &&
       grepl("IDL", pdf_overview$text, fixed = TRUE) &&
       grepl("17 %", pdf_overview$text, fixed = TRUE) &&
       grepl("UNASSIGNED", pdf_overview$text, fixed = TRUE) &&
       identical(pdf_overview$fill, "#2E7D4F") &&
       !grepl("DRAW", pdf_overview$text, fixed = TRUE),
       "rack PDF overview keeps watts/scheduler/metrics; fill colour carries power state")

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

# --- R26 power contributor trace + sparse coverage --------------------------
# Live-data mapping audit: the global "N / M servers reporting" KPI sums the
# same per-rack aggregates the headers render, so every contributor must be
# traceable to exactly one rack, and every not-placed reporter must be
# reported — never silently dropped.

# cops_power_contributors on the mreg fixture: pw01/pw03 report (400+300),
# pw02/pw04/pw06 resolve but lack valid readings, pw05 has no snapshot node,
# sw01 is a switch (never a power row).
contrib <- cops_power_contributors(mreg, mreg_layout)
by_host <- vapply(contrib, function(r) r$hostname, "")
expect(identical(length(contrib), 6L),
       "contributor trace emits one row per server device + not-placed reporters")
expect(identical(by_host[1:6], c("pw01", "pw02", "pw03", "pw04", "pw05", "pw06")),
       "contributor rows sort by rack RU desc (U10,U9,U8,U6,U3,U2)")
st <- stats::setNames(vapply(contrib, function(r) r$resolution_status, ""), by_host)
expect(identical(st[["pw01"]], "OK") && identical(st[["pw03"]], "OK"),
       "finite ok-status readings classify OK")
expect(identical(st[["pw02"]], "INVALID_POWER") &&
       identical(st[["pw04"]], "INVALID_POWER") &&
       identical(st[["pw06"]], "INVALID_POWER"),
       "resolved nodes without a valid reading classify INVALID_POWER")
expect(identical(st[["pw05"]], "ALIAS_NOT_RESOLVED"),
       "an inventory device with no snapshot node classifies ALIAS_NOT_RESOLVED")
expect(!"sw01" %in% by_host,
       "non-server kinds never appear in the contributor trace")
# sum(contributor power) == rack aggregate == KPI total — one number, three views.
ok_w <- vapply(contrib, function(r) if (identical(r$resolution_status, "OK")) r$power_w else NA_real_, 0)
expect(identical(sum(ok_w[is.finite(ok_w)]), mreg$racks$RA$power_w),
       "contributor watts sum to the rack aggregate exactly")
expect(identical(cops_rack_workspace_summary(mreg)$power_w, mreg$racks$RA$power_w),
       "workspace KPI equals the rack aggregate sum")

# NOT_PLACED reporter: a snapshot node with power that no device claims.
mreg2_nodes <- mreg_nodes
mreg2_nodes$loose01 <- list(bmc = list(power_state = "on",
            power_w = list(value = 99, status = "ok", unit = "W")))
mreg2 <- cops_merge_local_racks(list(nodes = mreg2_nodes), mreg_layout)
contrib2 <- cops_power_contributors(mreg2, mreg_layout)
st2 <- stats::setNames(vapply(contrib2, function(r) r$resolution_status, ""),
                       vapply(contrib2, function(r) r$hostname, ""))
expect(identical(st2[["loose01"]], "NOT_PLACED") && "loose01" %in% mreg2$not_placed,
       "a reporting node outside the layout is NOT_PLACED, not lost")
expect(identical(mreg2$racks$RA$power_w, 700) &&
       identical(cops_rack_workspace_summary(mreg2)$power_w, 700),
       "LIVE RACK POWER counts physically racked reporters only")

# Sparse coverage fixture (spec CASE A/B): five racks, reporters only in KH03.
sparse_csv <- tempfile(fileext = ".csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "r1a,KH01,10,1,cpu,,,", "r1b,KH01,11,1,cpu,,,",
             "r3a,KH03,20,1,cpu,,,", "r3b,KH03,21,1,cpu,,,",
             "r5a,KH05,30,1,cpu,,,", "r5b,KH05,31,1,cpu,,,",
             "r7a,KH07,10,1,cpu,,,", "r9a,KH09,10,1,cpu,,,"), sparse_csv)
sparse_layout <- cops_load_local_racks(sparse_csv)
sparse_nodes <- list(
  r3a = list(hostname = "r3a", bmc = list(power_state = "on",
             power_w = list(value = 1900, status = "ok", unit = "W"))),
  r3b = list(hostname = "r3b", bmc = list(power_state = "on",
             power_w = list(value = 1900, status = "ok", unit = "W"))),
  # A resolved-but-not-reporting node keeps INVALID_POWER honest.
  r5a = list(hostname = "r5a", bmc = list(power_state = "on", power_w = NA_real_)))
sparse <- cops_merge_local_racks(list(nodes = sparse_nodes), sparse_layout)
sparse_sum <- cops_rack_workspace_summary(sparse)
expect(identical(sparse_sum$power_w, 3800) &&
       identical(as.integer(sparse_sum$power_reporting), 2L) &&
       identical(as.integer(sparse_sum$power_expected), 8L),
       "sparse fixture KPI totals only KH03's two reporters over 8 racked servers")
# Structural per-rack check (spec 7): every rack's power_w/reporting/missing
# recomputes from its own device list — never inherited, never averaged.
for (rn in names(sparse$racks)) {
  rk <- sparse$racks[[rn]]
  expect(identical(rk$power_w, cops_rack_power_aggregate(
    sparse_layout$racks[[rn]]$devices, sparse$nodes, cops_resolve_node
  )$power_w), sprintf("rack %s power_w must equal its own device aggregate", rn))
}
expect(is.null(sparse$racks$KH01$power_w) && is.null(sparse$racks$KH09$power_w),
       "zero-reporter racks carry NULL draw (sparse coverage is not a bug)")
expect(grepl("3.80 kW", as.character(cops_rack_power_header_ui(sparse$racks$KH03)),
             fixed = TRUE),
       "the one reporting rack renders its numeric draw")
for (rn in c("KH01", "KH05", "KH07", "KH09")) {
  html <- as.character(cops_rack_power_header_ui(sparse$racks[[rn]]))
  exp_n <- sparse$racks[[rn]]$power_servers_missing +
           sparse$racks[[rn]]$power_servers_reporting
  expect(grepl("DRAW", html, fixed = TRUE) &&
         grepl(sprintf("0/%d reporting", exp_n), html, fixed = TRUE),
         sprintf("zero-reporter rack %s must label DRAW — with 0/N coverage", rn))
}
expect(grepl("power: no data (0/2 reporting)",
             cops_rack_summary_text(sparse$racks$KH01), fixed = TRUE),
       "rack subtitle exposes 0/N coverage when draw is unavailable")
unlink(sparse_csv)

# Alias resolution (spec 4/5): inventory node340 <-> snapshot node340t through
# the REAL registry — the same name-form divergence the live fleet carries.
# identity_registry.R sits under R/identity/ (not in the flat source loop).
if (file.exists("R/identity/identity_registry.R"))
  source("R/identity/identity_registry.R")
if (exists("cops_registry_init", mode = "function")) {
  reg_tmp <- tempfile("cops-power-alias-")
  dir.create(reg_tmp, recursive = TRUE)
  old_reg <- Sys.getenv("COPS_AGENT_REGISTRY", unset = NA)
  Sys.setenv(COPS_AGENT_REGISTRY = file.path(reg_tmp, "agent-registry.sqlite"))
  acon <- cops_registry_db()
  cops_registry_init(acon)
  cops_registry_upsert_asset(list(asset_id = "node-alias340",
                                  inventory_name = "node340",
                                  os_hostname = "node340t",
                                  slurm_name = "node340t",
                                  fqdn = "node340t.example.test"), acon)
  cops_registry_add_alias("node-alias340", "node340", "test", "authoritative", acon)
  cops_registry_add_alias("node-alias340", "node340t", "test", "authoritative", acon)
  alias_csv <- tempfile(fileext = ".csv")
  writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
               "node340,KX1,10,1,cpu,,,",
               "node341,KX1,11,1,cpu,,,"), alias_csv)
  alias_layout <- cops_load_local_racks(alias_csv)
  alias_nodes <- list(
    node340t = list(hostname = "node340t", bmc = list(power_state = "on",
                    power_w = list(value = 412, status = "ok", unit = "W"))),
    node341t = list(hostname = "node341t", bmc = list(power_state = "on",
                    power_w = list(value = 385, status = "ok", unit = "W"))))
  cops_registry_upsert_asset(list(asset_id = "node-alias341",
                                  inventory_name = "node341",
                                  os_hostname = "node341t"), acon)
  cops_registry_add_alias("node-alias341", "node341", "test", "authoritative", acon)
  amerge <- cops_merge_local_racks(list(nodes = alias_nodes), alias_layout)
  expect(identical(amerge$racks$KX1$power_w, 797),
         "rack aggregate resolves inventory compNNN to snapshot comptNNN via registry")
  expect(identical(amerge$nodes$node340t$location$rack, "KX1") &&
         identical(amerge$nodes$node340t$location$rack_unit, 10L),
         "alias-resolved node gets its rack location, not location=NULL")
  expect(!"node340t" %in% amerge$not_placed && !"node341t" %in% amerge$not_placed,
         "alias-resolved nodes must not be reported not-placed while racked")
  ac <- cops_power_contributors(amerge, alias_layout)
  ast <- stats::setNames(vapply(ac, function(r) r$resolution_status, ""),
                         vapply(ac, function(r) r$hostname, ""))
  expect(identical(ast[["node340"]], "OK") && identical(ast[["node341"]], "OK"),
         "contributor trace resolves the alias pair to OK")
  ac340 <- ac[[which(vapply(ac, function(r) r$hostname, "") == "node340")]]
  expect(identical(ac340$resolved_as, "os_hostname") &&
         identical(ac340$node_key, "node340t") &&
         identical(ac340$asset_id, "node-alias340") &&
         identical(ac340$inventory_name, "node340") &&
         identical(ac340$os_hostname, "node340t") &&
         identical(ac340$slurm_name, "node340t") &&
         identical(ac340$fqdn, "node340t.example.test"),
         "contributor row names the canonical field that resolved the alias")
  tbl <- cops_power_contributors_table(ac)
  expect(grepl("node340", tbl, fixed = TRUE) &&
         grepl("412", tbl, fixed = TRUE) && grepl("OK", tbl, fixed = TRUE),
         "contributor table renders the deterministic audit row")

  # DUPLICATE_IDENTITY: a second inventory row that resolves to an already-
  # claimed snapshot key must be flagged, never double-counted.
  cops_registry_add_alias("node-alias340", "alt340", "test", "authoritative", acon)
  dup_csv <- tempfile(fileext = ".csv")
  writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
               "node340,KX1,10,1,cpu,,,",
               "alt340,KX1,11,1,cpu,,,"), dup_csv)
  dup_layout <- cops_load_local_racks(dup_csv)
  dup_merge <- cops_merge_local_racks(
    list(nodes = list(node340t = alias_nodes$node340t)), dup_layout)
  expect(identical(dup_merge$racks$KX1$power_w, 412),
         "two inventory rows resolving to one node still contribute once")
  dc <- cops_power_contributors(dup_merge, dup_layout)
  dst <- vapply(dc, function(r) r$resolution_status, "")
  expect(identical(sum(dst == "DUPLICATE_IDENTITY"), 1L) &&
         identical(sum(dst == "OK"), 1L),
         "exactly one row claims node340t; the other is DUPLICATE_IDENTITY")
  unlink(dup_csv)

  # RACK_NOT_FOUND: a reporter whose claimed rack is absent from the layout.
  wr_data <- cops_merge_local_racks(list(nodes = list(
    stray = list(hostname = "stray", rack = "KH99",
                 bmc = list(power_state = "on",
                            power_w = list(value = 50, status = "ok"))))),
    alias_layout)
  wr <- cops_power_contributors(wr_data, alias_layout)
  wrst <- stats::setNames(vapply(wr, function(r) r$resolution_status, ""),
                          vapply(wr, function(r) r$hostname, ""))
  expect(identical(wrst[["stray"]], "RACK_NOT_FOUND"),
         "a reporter claiming a rack outside the layout is RACK_NOT_FOUND")

  cops_registry_close(acon)
  if (!is.na(old_reg)) Sys.setenv(COPS_AGENT_REGISTRY = old_reg)
  else Sys.unsetenv("COPS_AGENT_REGISTRY")
  unlink(alias_csv); unlink(reg_tmp, recursive = TRUE)
}

cat("rack workspace UI tests: OK\n")
