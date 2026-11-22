#!/usr/bin/env Rscript
# Isolated synthetic owner-side transaction proof, no production DB paths.
repo <- normalizePath(getwd())
tmp <- tempfile("cops-domain-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "registry.sqlite"),
  COPS_COLLECTION_DIR = file.path(tmp, "collection"),
  COPS_AUDIT_LOG = file.path(tmp, "audit.log"), COPS_BASE = repo,
  COPS_CONFIG_DIR = file.path(tmp, "config"),
  COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
  COPS_AUTH_RUNTIME_DB = file.path(tmp, "runtime.sqlite"))
dir.create(file.path(tmp, "config")); dir.create(file.path(tmp, "collection"))
csv <- file.path(tmp, "racks.csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "domain1,KH01,10,1,cpu,192.0.2.10,root,open",
  "domain2,KH01,12,1,cpu,192.0.2.11,root,open"), csv)
for (file in c("site.R", "utils.R", "api_client.R", "auth.R", "profile_registry.R",
               "rack_config.R", "identity/identity_registry.R", "inventory_validator.R",
               "inventory_csv.R", "inventory_live_sync.R", "inventory_edit.R",
               "asset_lifecycle.R", "read_models.R")) source(file.path(repo, "R", file))
source(file.path(repo, "cops-os/database/domain_service.R"))
COPS_RACKS_PATH <- csv
seed <- cops_inventory_mutate(csv, function(f) cops_inventory_csv_read(csv),
  actor = "seed", op = "fixture_seed", create_infra = TRUE)
stopifnot(isTRUE(seed$ok))
token <- paste(rep("a", 64), collapse = "")
auth_calls <- list()
authorize <- function(req, capability) {
  auth_calls[[length(auth_calls) + 1L]] <<- capability
  if (!identical(req$HTTP_X_COPS_SESSION, "valid-session"))
    return(list(status = 401L, code = "invalid_session"))
  if ("*" %in% capability && identical(req$HTTP_TEST_ROLE, "viewer"))
    return(list(status = 403L))
  list(status = 200L, actor = "authenticated-admin")
}
app <- cops_data_domain_app(token, csv, authorize)
request <- function(operation = "inventory.row.read", args = list(hostname = "domain1"),
                    session = "valid-session", service = token, role = "admin", raw_body = NULL,
                    request_id = "fixture-1") {
  body <- if (is.null(raw_body)) jsonlite::toJSON(list(operation = operation,
    args = args, request_id = request_id), auto_unbox = TRUE, null = "null") else raw_body
  input <- list(read = function(n) charToRaw(body)[seq_len(min(nchar(body, type = "bytes"), n))])
  response <- app$call(list(REQUEST_METHOD = "POST", PATH_INFO = "/v1/operations",
    HTTP_X_COPS_SERVICE = service, HTTP_X_COPS_SESSION = session,
    HTTP_TEST_ROLE = role, CONTENT_TYPE = "application/json",
    CONTENT_LENGTH = as.character(nchar(body, type = "bytes")), rook.input = input))
  list(status = response$status, body = jsonlite::fromJSON(response$body, simplifyVector = FALSE))
}
stopifnot(request(service = paste(rep("b", 64), collapse = ""))$status == 401L,
  length(auth_calls) == 0L, request(session = "forged")$status == 401L,
  request()$body$data$rack == "KH01", tail(auth_calls, 1L)[[1L]] == "inventory:view")
row <- list(hostname = "domain1", rack = "KH09", ru = "30", height = "2",
            profile = "cpu", bmc_ip = "192.0.2.10", bmc_user = "root", bmc_check = "open")
args <- list(hostname = "domain1", row = row, expected = list(rack = "KH01", ru = "10"))
stopifnot(request("inventory.row.save", args, role = "viewer")$status == 403L,
  request()$body$data$rack == "KH01")
save <- request("inventory.row.save", args)
stopifnot(save$status == 200L, isTRUE(save$body$ok), isTRUE(save$body$data$csv_exported),
          save$body$request_id == "fixture-1", tail(auth_calls, 1L)[[1L]] == "*")
# Canonical read opens a fresh connection: committed placement, projection and
# CSV outbox export agree, with no request-selected file or actor.
stopifnot(request()$body$data$rack == "KH09", request()$body$data$ru == "30",
  cops_inventory_csv_read(csv)$rack[cops_inventory_csv_read(csv)$hostname == "domain1"] == "KH09")
con <- cops_registry_db()
placement <- cops_registry_query(con, "SELECT rack, ru FROM rack_placements WHERE asset_id = ?",
  list(save$body$data$asset_id))
stopifnot(placement$rack == "KH09", placement$ru == 30L)
history <- cops_registry_query(con, "SELECT changed_by FROM asset_history WHERE asset_id = ? AND change_type = ?",
  list(save$body$data$asset_id, "rack_moved"))
stopifnot(nrow(history) > 0L, all(history$changed_by == "authenticated-admin"))
cops_registry_close(con)
stopifnot(request("inventory.row.save", args)$status == 409L)
# A conflicting RU transaction must roll back the placement and preserve export.
overlap <- args; overlap$expected <- NULL; overlap$row$rack <- "KH01"; overlap$row$ru <- "12"
stopifnot(request("inventory.row.save", overlap)$status == 409L,
          request()$body$data$rack == "KH09")
# Removal is a separate typed operation with fresh authorization: a viewer
# is denied, the admin delete commits in the canonical store, and a later
# read of the same hostname returns no row.
stopifnot(request("inventory.row.remove", list(hostname = "domain2"),
                  role = "viewer")$status == 403L)
removed <- request("inventory.row.remove", list(hostname = "domain2"))
stopifnot(removed$status == 200L, isTRUE(removed$body$ok),
          tail(auth_calls, 1L)[[1L]] == "*")
gone <- request(args = list(hostname = "domain2"))
stopifnot(gone$status == 200L, is.null(gone$body$data))
for (key in c("row", "remove", "actor", "path", "op", "sql")) {
  forged <- list(hostname = "domain1"); forged[[key]] <- "forged"
  stopifnot(request("inventory.row.remove", forged)$status == 400L)
}
for (key in c("actor", "path", "op", "remove", "live_keys", "live_hosts", "sql")) {
  forged <- args; forged[[key]] <- "forged"
  stopifnot(request("inventory.row.save", forged)$status == 400L)
}
# Live-reconcile ops: strict arg shapes, daemon-capable capability list, and
# the stamp lands beside the canonical file like the local mark.
dirty <- request("inventory.live.dirty", list())
stopifnot(dirty$status == 200L, isTRUE(dirty$body$data$dirty),
          "inventory:live" %in% tail(auth_calls, 1L)[[1L]],
          file.exists(paste0(csv, ".live-dirty")),
          request("inventory.live.dirty", list(path = "/etc/passwd"))$status == 400L)
sync <- request("inventory.live.sync", list(force = TRUE))
stopifnot(sync$status == 200L, is.logical(sync$body$data$changed),
          "inventory:live" %in% tail(auth_calls, 1L)[[1L]],
          request("inventory.live.sync", list(force = "yes"))$status == 400L,
          request("inventory.live.sync", list(path = csv))$status == 400L)
maint <- request("inventory.maintenance", list())
stopifnot(maint$status == 200L, isTRUE(maint$body$data$done),
          identical(tail(auth_calls, 1L)[[1L]], "inventory:live"),
          request("inventory.maintenance", list(path = csv))$status == 400L)
stopifnot(request("sql.execute", list(sql = "DROP TABLE assets"))$status == 400L,
  request(raw_body = "{invalid")$status == 400L,
  request(raw_body = paste(rep(" ", 262145L), collapse = ""))$status == 400L)
# Exceptions cannot reveal local file paths, SQL or internal diagnostics.
original <- cops_inventory_row_by_hostname
cops_inventory_row_by_hostname <- function(...) stop(paste("SELECT secret FROM", tmp))
failure <- request()
stopifnot(failure$status == 503L, !grepl(tmp, jsonlite::toJSON(failure$body)),
          failure$body$error$code == "operation_failed")
cops_inventory_row_by_hostname <- original
stopifnot(request()$body$data$rack == "KH09")
unlink(tmp, recursive = TRUE)
cat("data domain typed transaction tests: OK\n")
