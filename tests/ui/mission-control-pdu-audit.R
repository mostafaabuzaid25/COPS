#!/usr/bin/env Rscript
# Called only by the isolated UI harness. Exercise the actual placement
# mutation funnel and prove configured zero-U metadata is independent of it.
base <- normalizePath(Sys.getenv("COPS_APP_DIR"), mustWork = TRUE)
work <- normalizePath(dirname(Sys.getenv("COPS_AGENT_REGISTRY")), mustWork = TRUE)
stopifnot(identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"),
          startsWith(work, "/tmp/cops-ui-verify."))
for (key in c("COPS_AUTH_DB", "COPS_AUTH_RUNTIME_DB", "COPS_AGENT_REGISTRY", "COPS_RACKS"))
  stopifnot(startsWith(Sys.getenv(key), paste0(work, "/")))
setwd(base)
for (file in c("utils.R", "site.R", "startup_guard.R", "profile_registry.R",
               "identity/identity_registry.R", "api_client.R", "rack_pdu.R",
               "rack_config.R", "inventory_validator.R", "inventory_csv.R",
               "inventory_live_sync.R")) source(file.path("R", file))
cops_fixture_guard(app_dir = base)
COPS_RACKS_PATH <- Sys.getenv("COPS_RACKS")
config_path <- file.path(work, "rack_pdus.csv")
read_config <- function() paste(readLines(config_path, warn = FALSE), collapse = "\n")
before_config <- read_config()
snapshot_path <- file.path(work, "collection/snmp/pdu-kh03-a.json")
snapshot_hash <- unname(tools::md5sum(snapshot_path))
con <- cops_registry_db(); cops_registry_init(con)
read_pdus <- function() DBI::dbGetQuery(con, paste(
  "SELECT a.asset_id,a.inventory_name,a.profile,a.agent_id,a.bmc_ip,",
  "a.lifecycle_state,COALESCE(p.rack,'') rack,COALESCE(p.ru,'') ru",
  "FROM assets a LEFT JOIN rack_placements p USING(asset_id)",
  "WHERE a.profile='pdu' ORDER BY a.asset_id"))
pdus_before <- read_pdus()
placements_before <- DBI::dbGetQuery(con,
  "SELECT asset_id,rack,ru,height FROM rack_placements ORDER BY asset_id")
used <- integer(0)
for (i in seq_len(nrow(placements_before))) {
  row <- placements_before[i, ]
  if (identical(row$rack, "KH03"))
    used <- c(used, seq.int(as.integer(row$ru) - as.integer(row$height) + 1L,
                            as.integer(row$ru)))
}
height <- DBI::dbGetQuery(con, "SELECT height FROM racks WHERE rack='KH03'")$height[[1L]]
target <- setdiff(seq.int(as.integer(height), 1L), used)[[1L]]
before <- cops_inventory_frame_db(con)
stopifnot(nrow(pdus_before) >= 4L,
          all(!nzchar(pdus_before$rack)), all(!nzchar(pdus_before$ru)))
res <- cops_inventory_mutate(COPS_RACKS_PATH, function(frame) {
  index <- which(frame$hostname == "unr001")
  stopifnot(length(index) == 1L)
  frame$rack[index] <- "KH03"; frame$ru[index] <- as.character(target)
  frame$height[index] <- "1"
  frame
}, actor = "ui-pdu-regression", op = "fixture_placement_edit")
stopifnot(isTRUE(res$ok))
after <- cops_inventory_frame_db(con)
pdus_after <- read_pdus()
placements_after <- DBI::dbGetQuery(con,
  "SELECT asset_id,rack,ru,height FROM rack_placements ORDER BY asset_id")
keep <- function(frame) {
  frame <- frame[frame$asset_id != "as-unr001", , drop = FALSE]
  rownames(frame) <- NULL
  frame
}
config <- cops_load_rack_pdu_config(config_path)
layout <- cops_load_local_racks(COPS_RACKS_PATH)
slots <- cops_rack_pdu_slots("KH03", layout$racks$KH03$devices, config)
unknown <- after[after$hostname == "pdu-kh03-b", , drop = FALSE]
snap <- jsonlite::read_json(snapshot_path, simplifyVector = FALSE)
checks <- list(
  canonical_mutation_succeeded = isTRUE(res$ok),
  configured_metadata_byte_identical = identical(before_config, read_config()),
  complete_snmp_snapshot_byte_identical = identical(snapshot_hash, unname(tools::md5sum(snapshot_path))),
  all_pdu_identity_and_unplaced_facts_retained = identical(pdus_before, pdus_after),
  all_other_physical_placements_retained = identical(keep(placements_before), keep(placements_after)),
  no_integer_ru_pdu_placements = all(!nzchar(pdus_after$rack)) && all(!nzchar(pdus_after$ru)),
  verified_a_configured_in_slot_1 = identical(slots[[1L]]$device, "pdu-kh03-a") && identical(slots[[1L]]$source, "configured"),
  verified_a_electrical_metadata_retained = identical(slots[[1L]]$amps, "30") && identical(slots[[1L]]$voltage, "208") && identical(slots[[1L]]$phase, "1"),
  unknown_b_is_canonical_not_placed_pdu = nrow(unknown) == 1L && identical(unknown$profile, "pdu") && !nzchar(unknown$rack) && !nzchar(unknown$ru),
  unknown_b_never_claims_a_rail = !any(vapply(slots, function(slot) identical(slot$device, "pdu-kh03-b"), logical(1))),
  normalized_snmp_power_retained = identical(snap$metrics$power.output_watts$value, 1520L) || identical(snap$metrics$power.output_watts$value, 1520),
  unavailable_humidity_stays_absent = is.null(snap$metrics$humidity)
)
cops_registry_close(con)
cat("AUDIT_JSON=", as.character(jsonlite::toJSON(list(checks = checks,
  placement = list(hostname = "unr001", rack = "KH03", ru = target, height = 1L),
  pdus_before = pdus_before, pdus_after = pdus_after, slots = slots),
  auto_unbox = TRUE, null = "null")), "\n", sep = "")
if (!all(unlist(checks))) quit(status = 1L)
