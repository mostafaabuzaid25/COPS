#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

config_path <- tempfile("cops-rack-pdus-", fileext = ".csv")
on.exit(unlink(config_path), add = TRUE)

cops_save_rack_pdu_slot(
  "KH12", 4L,
  list(device = "pdu-kh12-b", amps = "60", voltage = "208",
       phase = "3", feed = "UPS-B", label = "Rear right B"),
  path = config_path
)
config <- cops_load_rack_pdu_config(config_path)
expect(nrow(config) == 1L && identical(config$amps[1], "60"),
       "PDU bay configuration must persist rated amperage")
expect(identical(config$phase[1], "3") && identical(config$feed[1], "UPS-B"),
       "PDU bay configuration must persist phase and feed identity")

legacy_pdus <- list(
  list(device = "pdu-kh12-u02", kind = "pdu", ru = NA_integer_, bay = "1.1",
       cluster = "pdu", node_class = "pdu"),
  list(device = "pdu-kh12-30a-u10", kind = "pdu", ru = NA_integer_,
       bay = "1.2", cluster = "pdu", node_class = "pdu")
)
slots <- cops_rack_pdu_slots("KH12", legacy_pdus, config)
expect(length(slots) == 4L, "every rack must expose exactly four vertical PDU bays")
expect(identical(vapply(slots, `[[`, "", "side"), c("left", "left", "right", "right")),
       "PDU bays must render as two left and two right zero-U positions")
expect(identical(slots[[1]]$device, "pdu-kh12-u02") &&
       identical(slots[[2]]$device, "pdu-kh12-30a-u10"),
       "inventory PDU assets must bind to their explicit bay value")
expect(identical(slots[[2]]$amps, "30"),
       "a rating embedded in a legacy PDU identity may be labeled as inferred")
expect(identical(slots[[4]]$device, "pdu-kh12-b") && identical(slots[[4]]$amps, "60"),
       "explicit bay configuration must remain authoritative")

# No automatic bay assignment: an inventory PDU without a bay claims no slot.
unbayed <- cops_rack_pdu_slots("KH12", list(
  list(device = "pdu-unplaced", kind = "pdu", ru = NA_integer_, bay = "",
       cluster = "", node_class = "")
), cops_rack_pdu_empty_frame())
expect(!any(vapply(unbayed, function(s) identical(s$device, "pdu-unplaced"),
                   logical(1))),
       "a PDU row without an explicit bay must never be auto-assigned")

# Duplicate bay claims are visible: NO authoritative owner — every
# claimant (including the sitting owner) moves into the conflict list.
dup_slots <- cops_rack_pdu_slots("KH12", list(
  list(device = "pdu-a", kind = "pdu", bay = "1.1"),
  list(device = "pdu-b", kind = "pdu", bay = "1.1")
), cops_rack_pdu_empty_frame())
expect(!nzchar(dup_slots[[1]]$device),
       "a contested bay must have no authoritative owner")
dup_conflict <- dup_slots[[1]]$conflict %||% character(0)
expect("pdu-a" %in% dup_conflict && "pdu-b" %in% dup_conflict,
       "every claimant of a duplicated bay must be marked conflicted")
expect(grepl("CONFLICT", as.character(cops_render_vertical_pdu(dup_slots[[1]])),
            fixed = TRUE),
       "a conflicted bay must render a visible conflict marker")

# Three-way contention and a configured-slot contest also leave no owner.
tri_slots <- cops_rack_pdu_slots("KH12", list(
  list(device = "pdu-a", kind = "pdu", bay = "1.1"),
  list(device = "pdu-b", kind = "pdu", bay = "1.1"),
  list(device = "pdu-c", kind = "pdu", bay = "1.1")
), cops_rack_pdu_empty_frame())
expect(!nzchar(tri_slots[[1]]$device) &&
       length(tri_slots[[1]]$conflict %||% character(0)) == 3L,
       "three claimants on one bay produce a three-way visible conflict")

# Layout level: BOTH claimants carry PDU_BAY_CONFLICT; unrelated devices
# are unaffected and ordinary integer-RU overlap still quarantines.
dup_layout_path <- tempfile("cops-rack-pdu-duplayout-", fileext = ".csv")
on.exit(unlink(dup_layout_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "node-kh15,KH15,10,1,cpu,,,-",
  "pdu-kh15-a,KH15,1.2,0,pdu,,,-",
  "pdu-kh15-b,KH15,1.2,0,pdu,,,-",
  "pdu-kh15-c,KH15,1.4,0,pdu,,,-"
), dup_layout_path)
dup_layout <- cops_load_local_racks(dup_layout_path)
expect(isTRUE(dup_layout$configured) &&
       identical(dup_layout$racks$KH15$used_units, 1L),
       "duplicate PDU bays must not break the rack layout")
dup_status <- vapply(dup_layout$racks$KH15$devices,
                     function(d) cops_or_dash(d$placement_status, ""), "")
names(dup_status) <- vapply(dup_layout$racks$KH15$devices,
                            function(d) cops_or_dash(d$device, ""), "")
expect(identical(unname(dup_status[c("pdu-kh15-a", "pdu-kh15-b")]),
                 c("PDU_BAY_CONFLICT", "PDU_BAY_CONFLICT")),
       "every claimant of a duplicated bay is PDU_BAY_CONFLICT")
expect(identical(unname(dup_status["pdu-kh15-c"]), "PLACED"),
       "an uncontested PDU bay claim is unaffected by a sibling conflict")
expect("pdu-kh15-a" %in% names(dup_layout$device_rack) &&
       identical(dup_layout$device_rack[["pdu-kh15-a"]]$placement_status,
                 "PDU_BAY_CONFLICT"),
       "device placement lookup exposes the conflict status")
dup_rack_slots <- cops_rack_pdu_slots(
  "KH15", dup_layout$racks$KH15$devices, cops_rack_pdu_empty_frame())
expect(!nzchar(dup_rack_slots[[2]]$device) &&
       length(dup_rack_slots[[2]]$conflict %||% character(0)) == 2L &&
       identical(dup_rack_slots[[4]]$device, "pdu-kh15-c"),
       "the contested bay renders ownerless while the clean bay still binds")

html <- as.character(cops_render_vertical_pdu(slots[[4]]))
expect(grepl("60A", html, fixed = TRUE) && grepl("rack_pdu_slot_click", html, fixed = TRUE),
       "vertical PDU controls must show the rating and open bay details")

inventory_path <- tempfile("cops-rack-pdu-inventory-", fileext = ".csv")
on.exit(unlink(inventory_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "node01,KH12,10,1,cpu,10.0.0.1,root,lanplus",
  "pdu-kh12-u10,KH12,1.3,0,pdu,,,-"
), inventory_path)
layout <- cops_load_local_racks(inventory_path)
expect(isTRUE(layout$configured),
       "a vertical PDU bound to an explicit bay must not overlap horizontal equipment")
expect(identical(layout$racks$KH12$used_units, 1L),
       "zero-U vertical PDUs must not consume horizontal rack units")
expect(sum(vapply(layout$racks$KH12$devices, function(device) identical(device$kind, "pdu"), logical(1))) == 1L,
       "zero-U PDU assets must remain attached to their rack")
expect(identical(layout$device_rack[["pdu-kh12-u10"]]$bay, "1.3"),
       "a vertical PDU's bay must be recorded on the device placement")

# A PDU row with a plain integer RU is invalid placement — quarantined,
# not fatal to the rest of the layout.
bad_bay_path <- tempfile("cops-rack-pdu-badbay-", fileext = ".csv")
on.exit(unlink(bad_bay_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "node02,KH12,12,1,cpu,,,-",
  "pdu-kh12-bad,KH12,10,2,pdu,,,-"
), bad_bay_path)
bad_bay <- cops_load_local_racks(bad_bay_path)
expect(isTRUE(bad_bay$configured) &&
       identical(bad_bay$racks$KH12$used_units, 1L),
       "a malformed PDU placement must not kill the rack layout")
expect(any(grepl("1.1-1.4", bad_bay$issues, fixed = TRUE)) &&
       nrow(bad_bay$bad_rows) == 1L,
       "a malformed PDU placement is quarantined with a visible issue")

multi_u_path <- tempfile("cops-rack-multi-u-power-", fileext = ".csv")
on.exit(unlink(multi_u_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "dgx01,KH04,6,6,gpu,10.0.0.2,admin,lanplus"
), multi_u_path)
multi_u_layout <- cops_load_local_racks(multi_u_path)
multi_u_data <- list(nodes = list(dgx01 = list(
  bmc = list(power_w = list(value = 1560, status = "ok"))
)))
multi_u_merged <- cops_merge_local_racks(multi_u_data, multi_u_layout)
expect(identical(multi_u_merged$racks$KH04$power_w, 1560) &&
       identical(multi_u_merged$racks$KH04$power_servers_reporting, 1),
       "multi-U server power must be counted once per physical device")

rack_mount_path <- tempfile("cops-rack-mount-pdu-", fileext = ".csv")
on.exit(unlink(rack_mount_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "pdu-kh13-rack,KH13,20,2,rack_pdu,,,-"
), rack_mount_path)
rack_mount <- cops_load_local_racks(rack_mount_path)
expect(isTRUE(rack_mount$configured), "rack-mounted PDU inventory must load")
expect(identical(rack_mount$racks$KH13$used_units, 2L) &&
       identical(rack_mount$racks$KH13$free_units, 40),
       "rack-mounted PDUs must consume their configured RU height")
rack_mount_slots <- cops_build_local_rack_slots(rack_mount$racks$KH13)
rack_mount_origin <- Filter(function(slot) identical(slot$kind, "rack_pdu") &&
                              isTRUE(slot$is_origin), rack_mount_slots)[[1L]]
rack_mount_html <- as.character(cops_render_slot(rack_mount_origin, list(), "overview", "KH13"))
expect(grepl("cops-slot-rack-pdu", rack_mount_html, fixed = TRUE) &&
       grepl("height:34px", rack_mount_html, fixed = TRUE),
       "rack-mounted PDUs must render as height-aware equipment-column assets")
expect(identical(cops_kind_from_profile("Rack-mounted PDU", "power-a"), "rack_pdu") &&
       identical(cops_inventory_profile_normalize("horizontal pdu"), "rack_pdu"),
       "rack-mounted PDU aliases must normalize to the canonical rack kind")
rack_mount_validation <- cops_inventory_validate(rack_mount_path)
expect(identical(rack_mount_validation$rows$profile[[1L]], "rack_pdu"),
       "inventory validation must preserve the canonical rack-mounted PDU profile")

rack_mount_overlap_path <- tempfile("cops-rack-mount-pdu-overlap-", fileext = ".csv")
on.exit(unlink(rack_mount_overlap_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "pdu-kh13-rack,KH13,20,2,rack_pdu,,,-",
  "node-kh13-u19,KH13,19,1,cpu,,,-"
), rack_mount_overlap_path)
rack_mount_overlap <- cops_load_local_racks(rack_mount_overlap_path)
expect(isTRUE(rack_mount_overlap$configured) &&
       any(grepl("overlaps", rack_mount_overlap$issues, fixed = TRUE)) &&
       nrow(rack_mount_overlap$bad_rows) == 1L,
       "rack-mounted PDUs participate in overlap checks; the loser is quarantined")

bad <- tryCatch({
  cops_save_rack_pdu_slot("KH12", 1L, list(amps = "900"), path = config_path)
  ""
}, error = function(error) conditionMessage(error))
expect(grepl("Rated amps", bad, fixed = TRUE),
       "unsafe or implausible PDU current ratings must fail validation")

# ---------------------------------------------------------------------------
# PDU_BAY_REQUIRED: a pdu row with a blank ru is an unverified placement —
# it loads, renders in its rack, claims no bay, and is never auto-assigned.
unverified_path <- tempfile("cops-rack-pdu-unverified-", fileext = ".csv")
on.exit(unlink(unverified_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "node03,KH14,8,1,cpu,,,-",
  "pdu-kh14-unverified,KH14,,0,pdu,,,-",
  "pdu-kh14-verified,KH14,1.2,0,pdu,,,-"
), unverified_path)
unverified <- cops_load_local_racks(unverified_path)
expect(isTRUE(unverified$configured) &&
       identical(unverified$racks$KH14$used_units, 1L),
       "a PDU with blank ru must not break or inflate the rack layout")
unverified_dev <- Filter(function(d)
  identical(d$device, "pdu-kh14-unverified"),
  unverified$racks$KH14$devices)
expect(length(unverified_dev) == 1L &&
       identical(unverified_dev[[1]]$placement_status, "PDU_BAY_REQUIRED") &&
       !nzchar(unverified_dev[[1]]$bay),
       "blank-ru PDUs are loaded as PDU_BAY_REQUIRED with no bay claim")
expect(identical(unverified$device_rack[["pdu-kh14-unverified"]]$placement_status,
                 "PDU_BAY_REQUIRED"),
       "device placement lookup exposes the unverified status")
unverified_slots <- cops_rack_pdu_slots(
  "KH14", unverified$racks$KH14$devices, cops_rack_pdu_empty_frame())
expect(!any(vapply(unverified_slots, function(s)
  identical(s$device, "pdu-kh14-unverified"), logical(1))),
  "an unverified PDU never occupies a rail slot")
expect(any(vapply(unverified_slots, function(s)
  identical(s$device, "pdu-kh14-verified"), logical(1))),
  "a verified sibling still binds its explicit bay")
unverified_report <- cops_pdu_bay_report(unverified_path)
expect(identical(unverified_report$bay_required, "pdu-kh14-unverified") &&
       nrow(unverified_report$pdus) == 2L,
       "the read-only report names every unverified vertical PDU")
unverified_validation <- cops_inventory_validate(unverified_path)
expect(any(vapply(unverified_validation$warnings, function(w)
  grepl("PDU_BAY_REQUIRED", w$message, fixed = TRUE), logical(1))) &&
       unverified_validation$summary$errors == 0,
       "unverified bays surface as warnings, never silent errors")
unverified_merge <- cops_merge_local_racks(list(nodes = list()), unverified)
expect(identical(unverified_merge$racks$KH14$pdu_bay_required,
                 "pdu-kh14-unverified"),
       "the rack view carries unverified PDU names for the UI notice")

# --- Live telemetry enrichment ---------------------------------------------
# A consolidated snapshot (SNMP+HTTP merged) bound to a bay device surfaces
# on the slot: measured amps/watts, peak line load, module count, health,
# source, and poll age — all rendered on the rail card.
coll_dir <- tempfile("cops-rack-pdu-coll-")
dir.create(file.path(coll_dir, "snmp"), recursive = TRUE)
on.exit(unlink(coll_dir, recursive = TRUE), add = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = coll_dir)

fixture_snap <- list(
  asset_id = "pdu-kh99-card", device_class = "pdu",
  source = "HTTP", collector = "cops-infra",
  profile = "vertiv_liebert", quality = "good",
  metrics = list(
    power.input_watts = list(value = 2524.8, unit = "W", quality = "good"),
    electrical.current_amps = list(value = 7.71, unit = "A", quality = "good"),
    electrical.voltage_volts = list(value = 207.7, unit = "V", quality = "good"),
    power.capacity_used_pct = list(value = 25.7, unit = "%", quality = "good"),
    health.status = list(value = "normal", quality = "good")),
  tables = list(
    phases = list(
      `pdu1.L1` = list(module = "pdu1", line = "L1", voltage = 205.9,
                       current = 3.52, utilization_pct = 11.7,
                       state = "normal"),
      `pdu1.L2` = list(module = "pdu1", line = "L2", voltage = 209.2,
                       current = 4.36, utilization_pct = 14.5,
                       state = "normal"),
      `pdu2.L1` = list(module = "pdu2", line = "L1", voltage = 206.6,
                       current = 7.26, utilization_pct = 24.2,
                       state = "normal")),
    outlets = list(
      `1-1-1` = list(name = "Receptacle 1", state = "On"),
      `1-1-2` = list(name = "Receptacle 2", state = "On"),
      `1-1-3` = list(name = "Receptacle 3", state = "Off"))),
  diagnostics = list(
    transports = list(
      snmp = list(ok = FALSE, error = "Timeout: No Response",
                  latency_ms = 20075),
      http = list(attempted = TRUE, ok = TRUE, family = "rpc2",
                  latency_ms = 40))),
  collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
jsonlite::write_json(fixture_snap,
                     file.path(coll_dir, "snmp", "pdu-kh99-card.json"),
                     auto_unbox = TRUE, pretty = TRUE)

live <- cops_rack_pdu_live("pdu-kh99-card")
expect(!is.null(live) && identical(live$quality, "good"),
       "a bound device's consolidated snapshot must parse into slot telemetry")
expect(isTRUE(abs(live$watts - 2524.8) < 0.01) &&
       isTRUE(abs(live$amps - 7.71) < 0.01) &&
       isTRUE(abs(live$util_pct - 25.7) < 0.01),
       "live telemetry carries measured watts, amps, and peak line load")
expect(identical(live$modules, 2L),
       "module count comes from the distinct phase-table modules")
expect(identical(live$outlets_on, 2L) && identical(live$outlets_total, 3L),
       "outlet on/total counts come from the outlet table states")
expect(identical(live$health, "normal") && identical(live$source, "HTTP"),
       "health and source provenance ride the slot")
expect(length(live$transport_errors) == 1L &&
       grepl("SNMP", live$transport_errors),
       "a failed transport is named honestly for the card tooltip")
expect(is.null(cops_rack_pdu_live("pdu-never-polled")),
       "an unpolled device returns NULL — never polled, not unavailable")

live_config <- cops_load_rack_pdu_config(config_path)
live_slots <- cops_rack_pdu_slots(
  "KH99",
  list(list(device = "pdu-kh99-card", kind = "pdu", bay = "1.1")),
  live_config)
expect(!is.null(live_slots[[1]]$live) &&
       identical(live_slots[[1]]$live$quality, "good"),
       "a bay-bound device gains live telemetry on its slot")
expect(is.null(live_slots[[2]]$live),
       "an empty bay carries no live block")

# Rack draw cap: the consolidated module count scales the configured
# rating — one card reporting two strips is 2 x (30A x 208V x sqrt3),
# and the same device on two bays still counts once.
live_rack <- list(pdu_slots = list(
  list(slot = 1, device = "pdu-kh99-card", amps = "30",
       voltage = "208", phase = "3", live = live_slots[[1]]$live),
  list(slot = 2, device = "pdu-kh99-card", amps = "30",
       voltage = "208", phase = "3", live = live_slots[[1]]$live)))
expect(isTRUE(abs(cops_rack_pdu_capacity_w(live_rack) -
                    30 * 208 * sqrt(3) * 2) < 0.5),
       "capacity scales by live modules, deduped per device")
flat_rack <- list(pdu_slots = list(
  list(slot = 1, device = "pdu-offline", amps = "30",
       voltage = "208", phase = "3", live = NULL)))
expect(isTRUE(abs(cops_rack_pdu_capacity_w(flat_rack) -
                    30 * 208 * sqrt(3)) < 0.5),
       "an unpolled bay falls back to the single configured rating")
incomplete_rack <- list(pdu_slots = list(
  list(slot = 1, device = "pdu-norate", amps = "",
       voltage = "208", phase = "3", live = live_slots[[1]]$live)))
expect(is.na(cops_rack_pdu_capacity_w(incomplete_rack)),
       "missing electrical evidence never fabricates a cap")

# Card rendering: live bays show the measured load line + utilization
# fill; dead snapshots render an honest "no live data" state.
live_html <- as.character(cops_render_vertical_pdu(live_slots[[1]]))
expect(grepl("is-live", live_html, fixed = TRUE) &&
       grepl("7.7A", live_html, fixed = TRUE) &&
       grepl("2.52kW", live_html, fixed = TRUE) &&
       grepl("26%", live_html, fixed = TRUE),
       "a live bay renders measured amps, watts, and peak load")
expect(grepl("cops-vertical-pdu-load", live_html, fixed = TRUE) &&
       grepl("25.7%", live_html, fixed = TRUE),
       "the load bar carries the live utilization fill")
expect(grepl("Modules: 2", live_html, fixed = TRUE) &&
       grepl("Source: HTTP", live_html, fixed = TRUE) &&
       grepl("Outlets: 2 of 3 on", live_html, fixed = TRUE),
       "the card tooltip carries module, source, and outlet detail")

dead_snap <- fixture_snap
dead_snap$quality <- "unavailable"
dead_snap$metrics <- list()
dead_snap$tables <- list()
jsonlite::write_json(dead_snap,
                     file.path(coll_dir, "snmp", "pdu-dead.json"),
                     auto_unbox = TRUE)
dead_slots <- cops_rack_pdu_slots(
  "KH98",
  list(list(device = "pdu-dead", kind = "pdu", bay = "1.1")),
  live_config)
dead_html <- as.character(cops_render_vertical_pdu(dead_slots[[1]]))
expect(grepl("is-dead", dead_html, fixed = TRUE) &&
       grepl("no live data", dead_html, fixed = TRUE) &&
       grepl("SNMP: Timeout", dead_html, fixed = TRUE),
       "a failed snapshot renders an honest dead state, not a fake rating")

cat("rack vertical PDU tests: OK\n")
