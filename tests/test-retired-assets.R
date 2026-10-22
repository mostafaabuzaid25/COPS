#!/usr/bin/env Rscript

repo <- normalizePath(file.path(dirname(commandArgs(FALSE)[grep("^--file=", commandArgs(FALSE))]), ".."),
                      mustWork = FALSE)
if (!dir.exists(file.path(repo, "R"))) repo <- normalizePath(getwd())

tmp <- tempfile("cops-retired-assets-")
dir.create(tmp, recursive = TRUE)
on.exit(unlink(tmp, recursive = TRUE), add = TRUE)
archive <- file.path(tmp, "lib", "retired-assets")
inventory_path <- file.path(tmp, "racks.csv")

Sys.setenv(
  COPS_APP_DIR = repo,
  COPS_DEV_INSTANCE = "1",
  COPS_LIB_DIR = file.path(tmp, "lib"),
  # site.yml pins an absolute production registry path — a fixture must
  # override it explicitly or reads leak into production state.
  COPS_AGENT_REGISTRY = file.path(tmp, "lib", "agent-registry.sqlite"),
  COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
  COPS_RACKS = inventory_path,
  COPS_SITE_CONFIG = file.path(tmp, "site.yml"),
  COPS_RETIRED_ASSETS_DIR = archive
)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "inventory_csv.R"))
source(file.path(repo, "R", "inventory_validator.R"))
source(file.path(repo, "R", "inventory_live_sync.R"))
source(file.path(repo, "R", "retired_assets.R"))

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)

inventory <- data.frame(
  hostname = c("node01", "node02"), rack = c("KH01", "KH01"), ru = c("10", "8"),
  height = c("2", "2"), cluster = c("alpha", "alpha"),
  ssh_host = c("nodet01", "nodet02"), profile = c("gpu", "cpu"),
  bmc_ip = c("192.0.2.10", "192.0.2.11"), bmc_user = c("admin", "admin"),
  bmc_check = c("lanplus", "lanplus"), stringsAsFactors = FALSE
)
expect(cops_inventory_write(inventory, inventory_path), "test inventory write")

snapshot <- list(
  node = "nodet01", hostname = "node01", cluster = "alpha", profile = "gpu",
  collected_at = "2026-08-30T20:00:00Z",
  location = list(rack = "KH01", rack_unit = "10", height = "2"),
  hardware = list(status = "ok", manufacturer = "Example", model = "GX-1",
                  serial = "SER-001", password = "must-not-archive"),
  inventory = list(psus = list(list(name = "PSU1", status = "ok"))),
  bmc = list(status = "ok", power_state = "off", private_key = "must-not-archive"),
  ssh = list(status = "reachable", state = "collected"),
  slurm = list(status = "ok", state = "DRAINED", active_jobs = 0L),
  health = list(state = "HEALTHY"), jobs = list(), gpu = list(status = "ok"),
  sources = list(ipmi = list(state = "collected"), ssh = list(state = "collected"),
                 slurm = list(state = "collected"))
)

result <- cops_retire_asset(
  node = "nodet01", inventory_path = inventory_path, snapshot = snapshot,
  actor = "test-admin", reason = "Lifecycle replacement", root = archive
)
expect(isTRUE(result$ok), "retirement transaction succeeds")
expect(identical(result$removed_rows, 1L), "exactly one active inventory row removed")
expect(file.exists(result$path), "durable retired record exists")
expect(identical(as.character(file.info(result$path)$mode), "600"), "retired record is owner-readable only")

active <- cops_inventory_frame(inventory_path)
expect(identical(active$hostname, "node02"), "retired node removed from active inventory")

records <- cops_retired_records(archive)
expect(length(records) == 1L, "one retired record is listed")
record <- records[[1L]]
expect(identical(record$asset_name, "node01"), "canonical inventory hostname preserved")
expect(identical(record$inventory_rows[[1L]]$rack, "KH01"), "rack assignment preserved")
expect(identical(record$snapshot$hardware$model, "GX-1"), "hardware snapshot preserved")
expect(identical(record$retirement$reason, "Lifecycle replacement"), "retirement reason preserved")
expect(cops_retired_is("nodet01", records), "high-bandwidth alias is retired")
expect(cops_retired_is("node01", records), "canonical hostname is retired")

archive_json <- paste(readLines(result$path, warn = FALSE), collapse = "\n")
expect(!grepl("must-not-archive", archive_json, fixed = TRUE), "sensitive values are redacted")
expect(!grepl('"password"|"private_key"', archive_json), "sensitive keys are redacted")

filtered_inventory <- cops_retired_filter_inventory(inventory, records)
expect(identical(filtered_inventory$hostname, "node02"), "collector inventory filter excludes retired aliases")
filtered_snapshot <- cops_retired_filter_snapshot(list(nodes = list(nodet01 = snapshot,
  nodet02 = modifyList(snapshot, list(node = "nodet02", hostname = "node02"))), meta = list(node_count = 2L)), records)
expect(identical(names(filtered_snapshot$nodes), "nodet02"), "active snapshot excludes retired node")
expect(identical(filtered_snapshot$meta$node_count, 1L), "active node total is recomputed")

archived_node <- cops_retired_node(record)
expect(identical(archived_node$node, "nodet01"), "archived drawer keeps final node identity")
expect(identical(archived_node$retirement$retired_by, "test-admin"), "archived drawer exposes provenance")

duplicate <- tryCatch({
  cops_retire_asset("node01", inventory_path, snapshot, "test-admin", "duplicate", archive)
  NULL
}, error = identity)
expect(inherits(duplicate, "error"), "duplicate retirement is rejected")
expect(inherits(tryCatch(cops_retired_root("/", create = FALSE), error = identity), "error"),
       "unsafe archive root is rejected")

legacy_fields <- list(
  asset_name = "legacy-gpu01", aliases = "legacy-gpu-old\nlegacy-gpu-mgmt",
  retired_at = "2019-04-12", retired_by = "facilities", reason = "Predates COPS",
  rack = "KH09", ru = "14", height = "4", cluster = "historical",
  profile = "gpu", ssh_host = "legacy-gput01",
  bmc_ip = "192.0.2.90", bmc_user = "admin",
  bmc_check = "lanplus", manufacturer = "Example", model = "Legacy GX",
  serial = "LEG-001"
)
legacy <- cops_retired_create_legacy(legacy_fields, actor = "test-admin", root = archive,
                                     inventory_path = inventory_path)
expect(isTRUE(legacy$ok), "legacy retired asset can be recorded directly")
expect(identical(legacy$record$provenance$origin, "legacy_manual"),
       "legacy origin is explicit")
expect(identical(legacy$record$retirement$retired_at, "2019-04-12T00:00:00Z"),
       "historical retirement date is normalized")
legacy_id <- legacy$record$asset_id
legacy_fields$model <- "Legacy GX Rev B"
legacy_fields$reason <- "Predates COPS; archival correction"
updated <- cops_retired_update(legacy_id, legacy_fields, actor = "archive-editor",
                               root = archive, inventory_path = inventory_path)
expect(isTRUE(updated$ok), "retired asset record can be edited")
expect(identical(updated$record$asset_id, legacy_id), "retired asset identity remains stable")
expect(identical(updated$record$snapshot$hardware$model, "Legacy GX Rev B"),
       "editable hardware evidence is persisted")
expect(length(updated$record$history) == 2L, "retired record changes retain history")

active_collision <- legacy_fields
active_collision$asset_name <- "node02"
active_collision$aliases <- ""
collision <- tryCatch({
  cops_retired_create_legacy(active_collision, actor = "test-admin", root = archive,
                             inventory_path = inventory_path)
  NULL
}, error = identity)
expect(inherits(collision, "error"), "legacy archive cannot hide an active asset")

app_text <- paste(c(readLines(file.path(repo, "app.R"), warn = FALSE),
                    readLines(file.path(repo, "R/app_server.R"), warn = FALSE)), collapse = "\n")
node_ui_text <- paste(readLines(file.path(repo, "R", "node_ui.R"), warn = FALSE), collapse = "\n")
collect_text <- paste(readLines(file.path(repo, "R", "collect.R"), warn = FALSE), collapse = "\n")
for (needle in c('id = "cfg_inventory_asset_tabs"', 'tabPanel("Retired Assets"',
                 'class = "cops-asset-shell"', 'uiOutput("cfg_inventory_kpis")',
                 'class = "cops-asset-toolbar"', 'class = "cops-asset-table-wrap"',
                 'input$retired_add_legacy', 'input$retired_edit_selected',
                 'input$retired_edit_from_drawer', 'input$retired_form_save',
                 'cops_retired_create_legacy',
                 'input$retire_confirm', 'retired_inventory_table_rows_selected',
                 'cops_retired_filter_snapshot')) {
  expect(grepl(needle, app_text, fixed = TRUE), paste("application wiring missing", needle))
}
expect(!grepl('tabPanel("INVENTORY"', app_text, fixed = TRUE),
       "retirement UI must stay inside Config rather than adding a main navigation tab")
for (needle in c('cops_action_button("retire_node"', '"RETIRED ASSET"',
                 'retired = FALSE', 'cops_tab_retirement')) {
  expect(grepl(needle, node_ui_text, fixed = TRUE), paste("drawer wiring missing", needle))
}
expect(grepl("cops_retired_filter_inventory", collect_text, fixed = TRUE),
       "collector defense-in-depth filter is wired")

styles_text <- paste(readLines(file.path(repo, "www", "styles.css"), warn = FALSE), collapse = "\n")
for (needle in c(".cops-asset-hero", ".cops-asset-kpi-grid", ".cops-asset-status",
                 ".cops-asset-retired-summary", ".cops-retired-table-card")) {
  expect(grepl(needle, styles_text, fixed = TRUE), paste("inventory presentation missing", needle))
}

suppressPackageStartupMessages({
  library(shiny)
  library(ipaddress)
})
source(file.path(repo, "R", "app_sources.R"))
drawer_html <- as.character(cops_node_drawer(cops_retired_node(record), retired = TRUE,
                                             retirement_record = record))
expect(grepl("RETIRED ASSET", drawer_html, fixed = TRUE), "retired drawer is visibly labeled")
expect(grepl("Retirement", drawer_html, fixed = TRUE), "retired drawer includes provenance tab")
expect(!grepl("maint_drain|power_off|retire_node", drawer_html),
       "retired drawer does not expose operational actions")
active_drawer_html <- as.character(cops_node_drawer(cops_retired_node(record), retired = FALSE))
expect(grepl('id="retire_node"', active_drawer_html, fixed = TRUE),
       "active node drawer exposes the retirement action")
expect(!grepl('id="remove_node"', active_drawer_html, fixed = TRUE),
       "active node drawer no longer exposes destructive removal")

cat("retired asset tests: OK\n")
