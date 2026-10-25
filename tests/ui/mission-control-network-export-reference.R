# Independent read-only full-cache reference for actual Network downloads.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 2L, identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."),
          grepl("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$", args[[2L]]))
for (key in c("COPS_COLLECTION_FILE", "COPS_COLLECTION_DIR", "COPS_CACHE_DIR",
              "COPS_CONFIG_DIR", "COPS_LIB_DIR", "COPS_AGENT_REGISTRY"))
  stopifnot(startsWith(normalizePath(Sys.getenv(key), mustWork = FALSE), paste0(work, "/")))
source("R/utils.R"); source("R/site.R"); source("R/startup_guard.R")
cops_fixture_guard()
source("R/profile_registry.R"); source("R/cache.R")
source("R/network.R"); source("R/network_tree.R")
snapshot <- cops_cache_read_path(Sys.getenv("COPS_COLLECTION_FILE"), tier = "full")
stopifnot(is.list(snapshot$nodes), length(snapshot$nodes) > 0L)
model <- cops_network_build(snapshot)
stopifnot(is.list(model), nrow(model$interfaces_df) > 0L)
write.csv(model$interfaces_df, file.path(work, "network-reference.csv"), row.names = FALSE)
jsonlite::write_json(list(columns = names(model$interfaces_df), rows = model$interfaces_df),
  file.path(work, "network-reference-table.json"), dataframe = "rows", auto_unbox = TRUE, pretty = TRUE)
export <- list(
  # This is the only admitted difference: model construction has its own
  # clock. Preserve/validate the actual browser export timestamp verbatim.
  generated_at = args[[2L]],
  summary = model[c("node_count", "reachable", "subnet_count", "total_interfaces", "ipv4_count", "ipv6_count")],
  subnets = model$subnets, interfaces = model$interfaces, findings = model$findings)
jsonlite::write_json(export, file.path(work, "network-reference.json"), auto_unbox = TRUE, pretty = TRUE)
jsonlite::write_json(list(
  input_sha256 = digest::digest(Sys.getenv("COPS_COLLECTION_FILE"), algo = "sha256", file = TRUE),
  generation_id = snapshot$generation_id %||% snapshot$meta$generation_id,
  normalization = "generated_at only: actual downloaded timestamp retained verbatim; no operational field omitted",
  interface_rows = nrow(model$interfaces_df), columns = names(model$interfaces_df), summary = export$summary),
  file.path(work, "network-reference-metadata.json"), auto_unbox = TRUE, pretty = TRUE)
cat("Network reference: full guarded cache, canonical model; CSV/JSON every field preserved; generated_at only clock normalization.\n")
