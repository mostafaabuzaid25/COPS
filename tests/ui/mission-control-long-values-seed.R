# Guarded source fixture for long identity/network values; no UI DOM injection.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 1L, identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."))
for (key in c("COPS_AGENT_REGISTRY", "COPS_COLLECTION_DIR", "COPS_COLLECTION_FILE",
              "COPS_CONFIG_DIR", "COPS_AUTH_DB", "COPS_AUTH_RUNTIME_DB")) {
  stopifnot(startsWith(normalizePath(Sys.getenv(key), mustWork = FALSE), paste0(work, "/")))
}
source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R")
cops_fixture_guard()
source("R/profile_registry.R"); source("R/identity/identity_registry.R")
reference <- list(
  fqdn = "vm-mcp01.virtualization-lab.with-long-technical-identifiers.fixture.example.invalid",
  interface = "enp196s0f0np123",
  ipv6 = "2001:db8:1234:5678:9abc:def0:1234:5678/64",
  guest_uuid = "11111111-2222-4333-8444-555555555501"
)
stopifnot(nchar(reference$interface) <= 15L)
con <- cops_registry_db(); cops_registry_init(con)
before <- cops_registry_get_asset("as-vm-mcp01", con)
stopifnot(is.list(before), identical(before$profile, "cpu"))
cops_registry_upsert_asset(list(asset_id = "as-vm-mcp01", fqdn = reference$fqdn), con)
after <- cops_registry_get_asset("as-vm-mcp01", con)
keep <- setdiff(names(before), c("fqdn", "updated_at"))
stopifnot(identical(before[keep], after[keep]), identical(after$fqdn, reference$fqdn))
cops_registry_close(con)
file <- Sys.getenv("COPS_COLLECTION_FILE")
snapshot <- jsonlite::fromJSON(file, simplifyVector = FALSE)
stopifnot(is.list(snapshot$nodes$`hv-mcp01`$inventory$nics[[1L]]))
snapshot$nodes$`hv-mcp01`$inventory$nics[[1L]]$name <- reference$interface
snapshot$nodes$`hv-mcp01`$inventory$nics[[1L]]$ipv6 <- list(reference$ipv6)
snapshot$nodes$`vm-mcp01`$fqdn <- reference$fqdn
snapshot$generation_id <- paste0(snapshot$generation_id, "-long-values")
snapshot$meta$generation_id <- snapshot$generation_id
atomic_json <- function(value, target) {
  tmp <- paste0(target, ".long-values-tmp")
  jsonlite::write_json(value, tmp, auto_unbox = TRUE, digits = NA)
  stopifnot(file.rename(tmp, target))
}
atomic_json(snapshot, file)
rds <- file.path(dirname(file), "all.rds")
tmp <- paste0(rds, ".long-values-tmp"); saveRDS(snapshot, tmp)
stopifnot(file.rename(tmp, rds))
atomic_json(snapshot[c("generation_id", "generated_at", "meta")], file.path(dirname(file), "generation.json"))
atomic_json(reference, file.path(work, "long-values-reference.json"))
cat("Guarded long-value fixture: canonical guest FQDN/UUID, valid 15-character NIC and documentation-only IPv6 address.\n")
