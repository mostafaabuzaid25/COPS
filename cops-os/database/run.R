#!/usr/bin/env Rscript
# Loopback domain-service runner. Separate-container use goes through
# tls_proxy.py (cops-database-tls.service), which terminates TLS on the
# container's private-fabric address. No default production database paths.
args <- commandArgs(trailingOnly = TRUE)
option <- function(name, default = NULL) {
  at <- which(args == name)
  if (!length(at)) return(default)
  if (length(at) != 1L || at == length(args)) stop("invalid option: ", name)
  args[at + 1L]
}
allowed <- c("--site-config", "--port")
if (!length(args) || length(args) %% 2L || any(!args[seq.int(1L, length(args), by = 2L)] %in% allowed))
  stop("usage: run.R --site-config FILE [--port PORT]")
config <- option("--site-config")
if (is.null(config) || !file.exists(config)) stop("explicit existing --site-config is required")
# Validate raw values before canonical resolution can derive a default path.
required <- c("auth_db", "auth_runtime_db", "agent_registry", "auth_mode_file",
              "racks_file", "data_service_token_file")
yaml_config <- yaml::read_yaml(config)
if (!is.list(yaml_config) || !all(required %in% names(yaml_config)))
  stop("service site configuration must explicitly provide every store, export and secret path")
for (key in required) {
  value <- yaml_config[[key]]
  if (!is.character(value) || length(value) != 1L || is.na(value) ||
      !nzchar(value) || !startsWith(value, "/") || grepl("[[:cntrl:]]", value))
    stop("explicit nonempty absolute path required: ", key)
}
Sys.setenv(COPS_SITE_CONFIG = normalizePath(config))
script <- sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[1L])
repo <- normalizePath(file.path(dirname(script), "..", ".."))
setwd(repo)
for (f in c("utils.R", "site.R", "startup_guard.R", "api_client.R", "auth.R",
            "auth_config.R", "auth_storage.R", "auth_identity.R", "auth_sessions.R",
            "auth_permissions.R", "auth_access.R", "auth_mode.R", "auth_core.R", "cache.R",
            "profile_registry.R", "rack_pdu.R", "rack_config.R",
            "identity/identity_registry.R", "agent_store.R", "inventory_validator.R",
            "inventory_csv.R", "inventory_live_sync.R", "inventory_edit.R",
            "asset_lifecycle.R", "pagination.R", "read_models.R", "http_api.R"))
  source(file.path(repo, "R", f))
site <- cops_site()
cops_production_guard(site = site)
cops_fixture_guard()
for (key in setdiff(required, "racks_file")) {
  path <- site[[key]]
  if (!is.character(path) || length(path) != 1L || !startsWith(path, "/") || !file.exists(path))
    stop("configured existing absolute path required: ", key)
}
if (!is.character(site$racks_file) || !startsWith(site$racks_file, "/") ||
    !dir.exists(dirname(site$racks_file))) stop("absolute export path with existing parent required")
info <- file.info(site$data_service_token_file)
if (isTRUE(info$isdir) || is.na(info$size) || info$size > 65L || !identical(info$uname, unname(Sys.info()[["effective_user"]])) ||
    bitwAnd(as.integer(info$mode), 63L) != 0L ||
    nzchar(Sys.readlink(site$data_service_token_file))) stop("unsafe service token file")
service_token <- trimws(paste(readLines(site$data_service_token_file, warn = FALSE), collapse = ""))
if (!grepl("^[a-f0-9]{64}$", service_token)) stop("invalid service token")
port <- suppressWarnings(as.integer(option("--port", "0")))
if (is.na(port) || port < 0L || port > 65535L) stop("invalid listener port")
if (port == 0L) port <- httpuv::randomPort(host = "127.0.0.1")
source(file.path(repo, "cops-os", "database", "schema_preflight.R"))
cops_data_store_preflight(site)
# Existing runtime schema was verified read-only; suppress implicit first-open migration.
.cops_auth_runtime_ready[[cops_auth_runtime_db_path()]] <- TRUE
source(file.path(repo, "cops-os", "database", "domain_service.R"))
authorize <- function(req, capability) {
  auth <- cops_api_authenticate(req)
  if (is.null(auth$actor)) return(auth)
  if (!isTRUE(cops_actor_can(auth$actor, capability)))
    return(list(actor = NULL, status = 403L, code = "forbidden", message = "permission denied"))
  auth
}
server <- httpuv::startServer("127.0.0.1", port,
                             cops_data_domain_app(service_token, site$racks_file, authorize))
cat(as.character(jsonlite::toJSON(list(port = port, bind = "127.0.0.1",
    transport = "loopback behind tls_proxy.py for separate containers"), auto_unbox = TRUE)), "\n")
flush(stdout())
tryCatch(repeat { httpuv::service(100L) }, finally = httpuv::stopServer(server))
