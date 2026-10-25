#!/usr/bin/env Rscript
# Actual read-model handler + actual SQLite/keyset pagination. Fixture-only
# database boundaries isolate the predicate regression from registry lifecycle.
args <- commandArgs(trailingOnly = TRUE)
repo <- getwd()
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "pagination.R"))
source(if (length(args)) args[[1L]] else file.path(repo, "R", "read_models.R"))
Sys.setenv(COPS_CURSOR_KEY = "fixture-inventory-filter-key")
con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
hosts <- c("unr001", "unr002", "partial01", "placed01", "placed02")
inventory <- data.frame(
  row_id = seq_along(hosts), hostname = hosts, hostname_nat = hosts,
  bmc_ip = paste0("198.51.100.", seq_along(hosts)), bmc_user = "",
  bmc_check = "", rack = c("", "", "KH03", "KH03", "KH04"),
  ru = c("", "", "", "4", "8"), height = c("", "", "1", "1", "1"),
  profile = c("cpu", "gpu", "cpu", "cpu", "gpu"),
  cluster = c("alpha", "beta", "alpha", "alpha", "beta"),
  source_revision = "fixture", updated_at = "2026-10-25T00:00:00Z",
  asset_id = paste0("fixture-", hosts), stringsAsFactors = FALSE)
assets <- data.frame(asset_id = inventory$asset_id, status = "healthy",
  agent_id = paste0("agent-", hosts), agent_version = "fixture",
  last_seen = "2026-10-25T00:00:00Z", agent_bmc_ip = inventory$bmc_ip,
  bmc_ip_assigned = "", bmc_ip_assigned_by = "", bmc_ip_verified_at = "",
  bmc_ip_detected_at = "", profile = inventory$profile, desired_profile = "",
  stringsAsFactors = FALSE)
DBI::dbWriteTable(con, "inventory_rows", inventory)
DBI::dbWriteTable(con, "assets", assets)
# Only storage-boundary and response-encoding adapters; SQL predicate assembly
# and cursor construction are the unchanged functions loaded above.
cops_registry_db <- function() con
cops_registry_init <- function(...) invisible(NULL)
cops_registry_close <- function(...) invisible(NULL)
cops_inventory_rows_refresh <- function(...) "fixture"
ctx_time <- function(label, expr) force(expr)
cops_api_ok <- function(ctx, data, page = NULL, ...) list(data = data, page = page)
query <- function(params) cops_api_inventory_list(params, "fixture", new.env())
results <- list()
check <- function(name, params, expected) {
  actual <- query(c(list(limit = 100L), params))$data$hostname
  ok <- identical(sort(actual), sort(expected))
  results[[length(results) + 1L]] <<- ok
  cat(if (ok) "PASS " else "FAIL ", name, ": ",
      paste(actual, collapse = ","), "\n", sep = "")
}
check("query alone", list(q = "unr001"), "unr001")
check("Not placed alone", list(placement = "not_placed"), hosts[1:3])
for (filter in c("placement", "state")) {
  check(paste(filter, "Not placed AND hostname"),
        c(setNames(list("not_placed"), filter), list(q = "unr001")), "unr001")
  check(paste(filter, "Not placed AND profile"),
        c(setNames(list("not_placed"), filter), list(profile = "gpu")), "unr002")
  check(paste(filter, "Not placed AND cluster"),
        c(setNames(list("not_placed"), filter), list(cluster = "beta")), "unr002")
  check(paste(filter, "partially placed AND hostname"),
        c(setNames(list("not_placed"), filter), list(q = "partial01")), "partial01")
}
check("Placed AND hostname remains exact", list(placement = "placed", q = "placed01"), "placed01")
page <- query(list(placement = "not_placed", q = "unr001", limit = 1L))
ok <- identical(page$data$hostname, "unr001") && !page$page$has_more
results[[length(results) + 1L]] <- ok
cat(if (ok) "PASS " else "FAIL ", "filtered page has no spurious next cursor\n", sep = "")
DBI::dbDisconnect(con)
cat(sprintf("Inventory filter composition regression: %d/%d passed\n",
            sum(unlist(results)), length(results)))
if (!all(unlist(results))) quit(status = 1L)
