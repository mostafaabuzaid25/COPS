# Dedicated all-bound metadata fixture. It adds only loopback-test credentials
# and explicit TEST-NET BMC-map fallbacks; it never contacts any endpoint.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 1L, identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."))
source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R")
cops_fixture_guard()
for (key in c("COPS_AGENT_REGISTRY", "COPS_BMC_CREDS_FILE", "COPS_BMC_MAP_FILE"))
  stopifnot(startsWith(normalizePath(Sys.getenv(key), mustWork = FALSE), paste0(work, "/")))
suppressPackageStartupMessages(library(shiny))
source("R/app_sources.R")
targets <- c(cops_bmc_creds_path(), cops_site()$bmc_map_file)
stopifnot(all(vapply(targets, function(path)
  startsWith(normalizePath(path, mustWork = FALSE), paste0(work, "/")), logical(1))))
cops_fixture_guard(extra_paths = targets)
con <- cops_registry_db()
assets <- cops_registry_query(con,
  "SELECT asset_id, canonical_hostname, inventory_name FROM assets ORDER BY asset_id")
aliases <- cops_registry_query(con, "SELECT asset_id, alias FROM aliases")
cops_registry_close(con)
stopifnot(nrow(assets) > 0L, nrow(assets) <= 254L)
store <- .cops_bmc_creds_read()
stopifnot(length(store$profiles) > 0L)
profile <- as.character(store$profiles[[1L]]$id)
entries <- character()
for (i in seq_len(nrow(assets))) {
  a <- assets[i, , drop = FALSE]
  keys <- unique(c(a$canonical_hostname, a$inventory_name,
                   aliases$alias[aliases$asset_id == a$asset_id]))
  keys <- keys[!is.na(keys) & nzchar(keys)]
  for (key in keys) {
    store$node_credentials[[key]] <- profile
    entries <- c(entries, sprintf("%s:198.51.100.%d", key, i))
  }
}
stopifnot(isTRUE(.cops_bmc_creds_write(store)$ok))
writeLines(entries, cops_site()$bmc_map_file)
Sys.chmod(cops_site()$bmc_map_file, "0600")
cat("Collection all-bound fixture: explicit TEST-NET map and existing dummy profile for ",
    nrow(assets), " fixture assets; no placement/profile/snapshot records changed.\n", sep = "")
