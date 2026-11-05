#!/usr/bin/env Rscript
# Read-only compatibility checks against temporary synthetic SQLite stores.
repo <- normalizePath(getwd())
tmp <- tempfile("cops-schema-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "registry.sqlite"),
  COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
  COPS_AUTH_RUNTIME_DB = file.path(tmp, "runtime.sqlite"),
  COPS_CONFIG_DIR = file.path(tmp, "config"),
  COPS_COLLECTION_DIR = file.path(tmp, "collection"),
  COPS_AUDIT_LOG = file.path(tmp, "audit.log"), COPS_BASE = repo)
dir.create(file.path(tmp, "config")); dir.create(file.path(tmp, "collection"))
for (file in c("utils.R", "site.R", "startup_guard.R", "profile_registry.R",
               "auth_storage.R", "identity/identity_registry.R"))
  source(file.path(repo, "R", file))
source(file.path(repo, "cops-os/database/schema_preflight.R"))
cops_fixture_guard()
site <- list(agent_registry = file.path(tmp, "registry.sqlite"),
             auth_db = file.path(tmp, "auth.sqlite"),
             auth_runtime_db = file.path(tmp, "runtime.sqlite"))
create <- function(path, schema, version = NULL) {
  con <- DBI::dbConnect(RSQLite::SQLite(), path)
  for (sql in schema) DBI::dbExecute(con, sql)
  if (!is.null(version)) DBI::dbExecute(con, paste("PRAGMA user_version =", as.integer(version)))
  DBI::dbDisconnect(con)
}
create(site$agent_registry, cops_registry_schema(), COPS_REGISTRY_SCHEMA_VERSION)
create(site$auth_db, cops_auth_schema())
create(site$auth_runtime_db, cops_auth_runtime_schema())
paths <- unlist(site, use.names = FALSE)
hashes <- function() unname(tools::md5sum(paths))
before <- hashes()
stopifnot(isTRUE(cops_data_store_preflight(site)), identical(hashes(), before))
rejected <- function(pattern) {
  before <- hashes()
  result <- tryCatch({ cops_data_store_preflight(site); NULL }, error = identity)
  stopifnot(inherits(result, "error"), grepl(pattern, conditionMessage(result)),
            identical(hashes(), before))
}
execute <- function(path, sql) {
  con <- DBI::dbConnect(RSQLite::SQLite(), path)
  DBI::dbExecute(con, sql)
  DBI::dbDisconnect(con)
}
for (version in c(COPS_REGISTRY_SCHEMA_VERSION - 1L, COPS_REGISTRY_SCHEMA_VERSION + 1L)) {
  execute(site$agent_registry, paste("PRAGMA user_version =", version))
  rejected("registry schema version incompatible")
}
execute(site$agent_registry, paste("PRAGMA user_version =", COPS_REGISTRY_SCHEMA_VERSION))
execute(site$agent_registry, "INSERT INTO assets(asset_id,profile) VALUES ('fixture','cpu')")
stopifnot(isTRUE(cops_data_store_preflight(site)))
for (column in c("profile", "detected_profile", "desired_profile")) {
  execute(site$agent_registry, paste0("UPDATE assets SET ", column, "='GENERIC'"))
  rejected("retired registry profiles")
  execute(site$agent_registry, paste0("UPDATE assets SET ", column, "='cpu'"))
}
execute(site$auth_runtime_db, "DROP TABLE cas_tickets")
rejected("required database table missing")
unlink(site$auth_runtime_db)
create(site$auth_runtime_db, cops_auth_runtime_schema())
execute(site$auth_db, "ALTER TABLE user_capabilities RENAME COLUMN capability TO obsolete")
rejected("required database columns missing")
unlink(site$auth_db)
create(site$auth_db, cops_auth_schema())
execute(site$agent_registry, "DROP TABLE csv_sync_events")
rejected("required database table missing")
unlink(tmp, recursive = TRUE)
cat("data service read-only schema preflight tests: OK\n")
