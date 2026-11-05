# Read-only compatibility gate for the typed data service. Never migrates.
# Schema generators are evaluated only against disposable in-memory databases.
cops_data_store_preflight <- function(site) {
  fields <- c("agent_registry", "auth_db", "auth_runtime_db")
  for (field in fields) {
    path <- site[[field]]
    if (!is.character(path) || length(path) != 1L || is.na(path) ||
        !startsWith(path, "/") || !file.exists(path) || dir.exists(path))
      stop("existing absolute database path required: ", field)
  }
  if (!exists("COPS_REGISTRY_SCHEMA_VERSION", inherits = TRUE) ||
      !exists("COPS_PROFILE_RETIRED", inherits = TRUE))
    stop("canonical registry schema and profile definitions must be loaded")

  expected_schema <- function(statements) {
    memory <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    on.exit(DBI::dbDisconnect(memory))
    for (statement in statements) DBI::dbExecute(memory, statement)
    tables <- DBI::dbListTables(memory)
    stats::setNames(lapply(tables, function(table)
      DBI::dbGetQuery(memory, paste0("PRAGMA table_info(",
        DBI::dbQuoteIdentifier(memory, table), ")"))), tables)
  }
  registry_expected <- expected_schema(cops_registry_schema())
  auth_expected <- expected_schema(cops_auth_schema())
  runtime_expected <- expected_schema(cops_auth_runtime_schema())

  check_store <- function(path, expected, tables, registry = FALSE) {
    connection <- DBI::dbConnect(RSQLite::SQLite(), path,
                                  flags = RSQLite::SQLITE_RO)
    on.exit(DBI::dbDisconnect(connection))
    if (registry) {
      actual <- DBI::dbGetQuery(connection, "PRAGMA user_version")[[1L]]
      if (length(actual) != 1L || is.na(actual) ||
          actual != COPS_REGISTRY_SCHEMA_VERSION)
        stop("registry schema version incompatible; migration requires a separate procedure")
    }
    for (table in tables) {
      if (!DBI::dbExistsTable(connection, table))
        stop("required database table missing: ", table)
      actual <- DBI::dbGetQuery(connection, paste0("PRAGMA table_info(",
        DBI::dbQuoteIdentifier(connection, table), ")"))
      required <- expected[[table]]
      if (is.null(required) || !all(required$name %in% actual$name))
        stop("required database columns missing: ", table)
      # Additive columns are tolerated; existing column affinity must match.
      match_rows <- match(required$name, actual$name)
      if (!identical(toupper(actual$type[match_rows]), toupper(required$type)))
        stop("database column types incompatible: ", table)
    }
    if (registry) {
      retired <- COPS_PROFILE_RETIRED
      if (!is.character(retired) || !length(retired))
        stop("canonical retired profile definitions unavailable")
      placeholders <- paste(rep("?", length(retired)), collapse = ",")
      conditions <- vapply(c("profile", "detected_profile", "desired_profile"),
        function(column) sprintf("lower(COALESCE(%s,'')) IN (%s)",
          DBI::dbQuoteIdentifier(connection, column), placeholders), character(1L))
      stale <- DBI::dbGetQuery(connection,
        paste("SELECT COUNT(*) AS n FROM assets WHERE", paste(conditions, collapse = " OR ")),
        params = rep(as.list(retired), 3L))$n[[1L]]
      if (stale > 0L)
        stop("retired registry profiles require a separately approved migration")
    }
    invisible(TRUE)
  }
  check_store(site$agent_registry, registry_expected,
    c("assets", "rack_placements", "racks", "inventory_rows", "csv_sync_events"), registry = TRUE)
  check_store(site$auth_db, auth_expected, c("user_access", "user_capabilities"))
  check_store(site$auth_runtime_db, runtime_expected, names(runtime_expected))
  invisible(TRUE)
}
