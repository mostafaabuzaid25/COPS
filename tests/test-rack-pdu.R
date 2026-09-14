#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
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

# Duplicate bay claims are visible: first wins, the conflict is recorded.
dup_slots <- cops_rack_pdu_slots("KH12", list(
  list(device = "pdu-a", kind = "pdu", bay = "1.1"),
  list(device = "pdu-b", kind = "pdu", bay = "1.1")
), cops_rack_pdu_empty_frame())
expect(identical(dup_slots[[1]]$device, "pdu-a") &&
       "pdu-b" %in% cops_or_dash(dup_slots[[1]]$conflict, character(0)),
       "a duplicate bay claim must surface as a visible conflict")
expect(grepl("CONFLICT", as.character(cops_render_vertical_pdu(dup_slots[[1]])),
            fixed = TRUE),
       "a conflicted bay must render a visible conflict marker")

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

cat("rack vertical PDU tests: OK\n")
