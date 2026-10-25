# Source-backed private metadata delta for an observable native Refresh read.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 2L, identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"),
          args[[2L]] %in% c("change", "restore"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."))
for (key in c("COPS_AGENT_REGISTRY", "COPS_CONFIG_DIR", "COPS_AUTH_DB", "COPS_AUTH_RUNTIME_DB"))
  stopifnot(startsWith(normalizePath(Sys.getenv(key), mustWork = FALSE), paste0(work, "/")))
source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R")
cops_fixture_guard()
source("R/profile_registry.R"); source("R/identity/identity_registry.R")
con <- cops_registry_db(); cops_registry_init(con)
before <- cops_registry_get_asset("as-vm-mcp01", con)
stopifnot(is.list(before), identical(before$profile, "cpu"))
record <- file.path(work, "vm-refresh-state.json")
if (identical(args[[2L]], "change")) {
  state <- list(original = before$fqdn, changed = paste0("refreshed.", before$fqdn))
  stopifnot(nchar(state$changed) <= 253L)
  jsonlite::write_json(state, record, auto_unbox = TRUE)
  Sys.chmod(record, "0600")
} else {
  state <- jsonlite::fromJSON(record)
}
target <- if (identical(args[[2L]], "change")) state$changed else state$original
cops_registry_upsert_asset(list(asset_id = "as-vm-mcp01", fqdn = target), con)
after <- cops_registry_get_asset("as-vm-mcp01", con)
keep <- setdiff(names(before), c("fqdn", "updated_at"))
stopifnot(identical(before[keep], after[keep]), identical(after$fqdn, target))
cops_registry_close(con)
cat("Guarded VM Refresh metadata ", args[[2L]], ": canonical FQDN only; all other source fields preserved.\n", sep = "")
