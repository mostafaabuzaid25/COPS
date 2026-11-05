# Explicit synthetic state only. Invoked by test_domain_process.py.
repo <- normalizePath(getwd())
for (f in c("utils.R", "site.R", "startup_guard.R", "api_client.R", "auth.R",
            "auth_config.R", "auth_storage.R", "auth_identity.R", "auth_sessions.R",
            "auth_permissions.R", "auth_access.R", "auth_mode.R", "auth_core.R", "cache.R",
            "profile_registry.R", "rack_pdu.R", "rack_config.R",
            "identity/identity_registry.R", "agent_store.R", "inventory_validator.R",
            "inventory_csv.R", "inventory_live_sync.R", "inventory_edit.R",
            "asset_lifecycle.R", "pagination.R", "read_models.R", "http_api.R"))
  source(file.path(repo, "R", f))
cops_fixture_guard()
cops_auth_init_db()
con <- cops_auth_runtime_db()
now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
expires <- format(Sys.time() + 3600, "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
for (user in c("ops", "reader"))
  DBI::dbExecute(con,
    "INSERT INTO auth_sessions(session_id_hash,username,auth_method,created_at,last_activity_at,expires_at,status) VALUES (?,?,?,?,?,?,'ACTIVE')",
    list(as.character(openssl::sha256(paste0("fixture-", user))), user, "cas", now, now, expires))
cops_auth_db_close(con)
con <- cops_auth_db()
for (user in c("ops", "reader"))
  DBI::dbExecute(con,
    "INSERT INTO user_access(username,state,created_by,updated_by,previous_state) VALUES (?,'ALLOWED','fixture','fixture','')", list(user))
DBI::dbExecute(con, "INSERT INTO user_capabilities(username,capability,granted_by) VALUES ('reader','inventory:view','fixture')")
cops_auth_db_close(con)
csv <- cops_site()$racks_file
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "isolated-node,KH01,10,1,cpu,192.0.2.10,root,open"), csv)
COPS_RACKS_PATH <- csv
result <- cops_inventory_mutate(csv, function(frame) cops_inventory_csv_read(csv),
                               actor = "fixture", op = "seed", create_infra = TRUE)
stopifnot(isTRUE(result$ok))
cat("domain process fixture seeded\n")
