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
  list(device = "pdu-kh12-u02", kind = "pdu", ru = 2L, cluster = "pdu", node_class = "pdu"),
  list(device = "pdu-kh12-30a-u10", kind = "pdu", ru = 10L, cluster = "pdu", node_class = "pdu")
)
slots <- cops_rack_pdu_slots("KH12", legacy_pdus, config)
expect(length(slots) == 4L, "every rack must expose exactly four vertical PDU bays")
expect(identical(vapply(slots, `[[`, "", "side"), c("left", "left", "right", "right")),
       "PDU bays must render as two left and two right zero-U positions")
expect(identical(slots[[1]]$device, "pdu-kh12-u02") &&
       identical(slots[[2]]$device, "pdu-kh12-30a-u10"),
       "legacy inventory PDU assets must fill unconfigured bays deterministically")
expect(identical(slots[[2]]$amps, "30"),
       "a rating embedded in a legacy PDU identity may be labeled as inferred")
expect(identical(slots[[4]]$device, "pdu-kh12-b") && identical(slots[[4]]$amps, "60"),
       "explicit bay configuration must remain authoritative")

html <- as.character(cops_render_vertical_pdu(slots[[4]]))
expect(grepl("60A", html, fixed = TRUE) && grepl("rack_pdu_slot_click", html, fixed = TRUE),
       "vertical PDU controls must show the rating and open bay details")

inventory_path <- tempfile("cops-rack-pdu-inventory-", fileext = ".csv")
on.exit(unlink(inventory_path), add = TRUE)
writeLines(c(
  COPS_INVENTORY_HEADER,
  "node01,KH12,10,1,cluster,node01,node01,node01,CPU,10.0.0.1,root,lanplus",
  "pdu-kh12-u10,KH12,10,2,pdu,pdu-kh12-u10,pdu-kh12-u10,,PDU,,,-"
), inventory_path)
layout <- cops_load_local_racks(inventory_path)
expect(isTRUE(layout$configured),
       "a vertical PDU sharing a legacy RU hint with horizontal equipment must not overlap")
expect(identical(layout$racks$KH12$used_units, 1L),
       "zero-U vertical PDUs must not consume horizontal rack units")
expect(sum(vapply(layout$racks$KH12$devices, function(device) identical(device$kind, "pdu"), logical(1))) == 1L,
       "zero-U PDU assets must remain attached to their rack")

bad <- tryCatch({
  cops_save_rack_pdu_slot("KH12", 1L, list(amps = "900"), path = config_path)
  ""
}, error = function(error) conditionMessage(error))
expect(grepl("Rated amps", bad, fixed = TRUE),
       "unsafe or implausible PDU current ratings must fail validation")

cat("rack vertical PDU tests: OK\n")
