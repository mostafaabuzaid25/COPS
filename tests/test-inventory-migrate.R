#!/usr/bin/env Rscript

# Regression tests for inventory bundle export/import helpers and CLI.

repo <- normalizePath(file.path(dirname(commandArgs(FALSE)[grep("^--file=", commandArgs(FALSE))]), ".."),
                      mustWork = FALSE)
if (!dir.exists(file.path(repo, "R"))) repo <- normalizePath(getwd())

tmp <- tempfile("cops-inventory-migrate-")
dir.create(tmp, recursive = TRUE)
on.exit(unlink(tmp, recursive = TRUE), add = TRUE)
archive <- file.path(tmp, "lib", "retired-assets")
inventory_path <- file.path(tmp, "racks.csv")
bundle <- file.path(tmp, "inventory.json")

Sys.setenv(
  COPS_APP_DIR = repo,
  COPS_LIB_DIR = file.path(tmp, "lib"),
  # site.yml pins agent_registry to the production path explicitly —
  # COPS_LIB_DIR alone never reaches cops_registry_path(); every
  # inventory write now lands in the registry, so pin it outright.
  COPS_AGENT_REGISTRY = file.path(tmp, "lib", "agent-registry.sqlite"),
  COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
  COPS_RETIRED_ASSETS_DIR = archive
)

source(file.path(repo, "R", "app_sources.R"))
assign("COPS_RACKS_PATH", inventory_path, envir = .GlobalEnv)

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!isTRUE(all.equal(actual, expected))) stop(message, ": got ", deparse(actual),
                                                 ", expected ", deparse(expected), call. = FALSE)
}

inventory <- data.frame(
  hostname = c("node01", "node02"), rack = c("KH01", "KH01"), ru = c("10", "8"),
  height = c("2", "2"), cluster = c("alpha", "alpha"),
  ssh_host = c("nodet01", "nodet02"), profile = c("gpu", "cpu"),
  bmc_ip = c("192.0.2.10", "192.0.2.11"), bmc_user = c("admin", "admin"),
  bmc_check = c("ipmi_inband", "ipmi_inband"), stringsAsFactors = FALSE
)
expect(cops_inventory_write(inventory, inventory_path), "test inventory write")

# The standalone validator must load its own utility dependencies rather than
# relying on the Shiny application having sourced them first.
validator_output <- system2(
  file.path(repo, "bin", "cops-validate-inventory"),
  inventory_path, stdout = TRUE, stderr = TRUE)
expect(is.null(attr(validator_output, "status")),
       paste("standalone inventory validator failed:", paste(validator_output, collapse = "\n")))

# Export
json <- cops_inventory_export_bundle(bundle)
expect(file.exists(bundle), "bundle path was written")
expect(identical(as.character(file.info(bundle)$mode), "600"), "bundle is owner-readable only")

data <- jsonlite::fromJSON(json, simplifyDataFrame = TRUE)
expect_equal(names(data), c("export_at", "active", "retired"),
             "bundle has the three required top-level keys")
expect_equal(nrow(data$active), 2L, "bundle active has two rows")
expect_equal(data$active$hostname, inventory$hostname,
             "bundle active preserves hostnames")

# Import the same bundle
# v16: the durable outbox exports only on a real placement diff — a
# byte-identical re-import converges without touching the file (and so
# writes no .prev).  Move one row's RU so this import exercises the
# backup path.
parsed_mod <- jsonlite::fromJSON(bundle, simplifyDataFrame = FALSE)
parsed_mod$active[[1]]$ru <- "20"
result <- cops_inventory_import_bundle(parsed_mod, actor = "test-migrator")
expect_equal(result$active, 2L, "import wrote two active rows")
expect_equal(result$retired_written, 0L, "import wrote no retired records")
expect_equal(result$retired_skipped, 0L, "import skipped no retired records")

# A real-diff export preserves the previous file as .prev
backups <- list.files(dirname(inventory_path), pattern = "^racks.csv.prev")
expect(length(backups) >= 1L, "import backed up existing inventory")

# Import from a parsed list into a fresh path
inventory_path2 <- file.path(tmp, "racks2.csv")
assign("COPS_RACKS_PATH", inventory_path2, envir = .GlobalEnv)
parsed <- jsonlite::fromJSON(bundle, simplifyDataFrame = FALSE)
result2 <- cops_inventory_import_bundle(parsed, actor = "test-migrator")
expect_equal(result2$active, 2L, "import from parsed list wrote two active rows")

# Errors for missing/invalid bundle
expect_error <- function(expr, msg) {
  err <- tryCatch(expr, error = function(e) e)
  expect(inherits(err, "error"), msg)
}
expect_error(cops_inventory_import_bundle(file.path(tmp, "no-such.json")),
             "missing bundle file must error")
expect_error(cops_inventory_import_bundle(123L),
             "non-character non-list bundle must error")

cat("inventory migrate tests: OK\n")
