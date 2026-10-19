# R/identity/identity_registry.R — COPS Agent/Asset Registry (SQLite).
#
# Canonical identity store for the Target Agent architecture.  Assets are
# keyed by stable `asset_id` — never by hostname, slurm_name, or ssh_host.
# Those live in `assets` columns plus the `aliases` table so many names can
# resolve to one asset.
#
# Provenance: every discovered durable fact is recorded in `provenance`
# (value + source + confidence + observed_at) so configured values are never
# conflated with discovered ones.  Disagreements surface in
# not silent overwrites.
#
# Concurrency: the registry is written by the Shiny process, the refresh
# daemon, and the API heartbeat path.  SQLite with a busy timeout handles
# the writer overlap the same way auth_storage.R does.

# ---------------------------------------------------------------------------
# Database plumbing
# ---------------------------------------------------------------------------

cops_registry_path <- function() {
  env <- Sys.getenv("COPS_AGENT_REGISTRY", "")
  if (nzchar(env)) return(env)
  if (exists("cops_site")) {
    site <- tryCatch(cops_site(), error = function(e) list())
    reg <- as.character(site$agent_registry %||% "")[1L]
    if (nzchar(reg)) return(reg)
    lib <- as.character(site$lib_dir %||% "")[1L]
    if (nzchar(lib)) return(file.path(lib, "agent-registry.sqlite"))
  }
  "/var/lib/cops/agent-registry.sqlite"
}

cops_registry_db <- function() {
  # Fixture isolation: a declared dev instance must never even OPEN the
  # production registry (reads included) — site.yml can pin an absolute
  # production path that loose env scoping fails to override.
  if (identical(Sys.getenv("COPS_DEV_INSTANCE"), "1") &&
      exists("cops_fixture_guard", mode = "function"))
    cops_fixture_guard(extra_paths = cops_registry_path())
  dir.create(dirname(cops_registry_path()), recursive = TRUE,
             showWarnings = FALSE, mode = "0750")
  # WAL migration + per-connection pragmas live in cops_sqlite_open(); the
  # schema itself is applied by cops_registry_init() at the call sites that
  # need it.
  cops_sqlite_open(cops_registry_path(), foreign_keys = TRUE)
}

cops_registry_close <- function(con) {
  tryCatch(DBI::dbDisconnect(con), error = function(e) NULL)
}

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------

cops_registry_schema <- function() {
  c(
    "CREATE TABLE IF NOT EXISTS assets (
      asset_id TEXT PRIMARY KEY,
      agent_id TEXT,
      inventory_name TEXT,
      os_hostname TEXT,
      fqdn TEXT,
      ssh_host TEXT,
      ssh_port INTEGER,
      cluster TEXT,
      slurm_name TEXT,
      slurm_hostname TEXT,
      slurm_addr TEXT,
      profile TEXT DEFAULT 'generic',
      physical_profile TEXT,
      profile_mode TEXT,
      profile_source TEXT,
      profile_previous TEXT,
      machine_id_hash TEXT,
      product_uuid TEXT,
      serial TEXT,
      agent_version TEXT,
      api_version TEXT,
      schema_version TEXT,
      build_sha TEXT,
      certificate_serial TEXT,
      certificate_expiry TEXT,
      certificate_fingerprint TEXT,
      status TEXT DEFAULT 'enrollment_pending',
      last_seen TEXT,
      last_identity_refresh TEXT,
      last_snapshot TEXT,
      update_channel TEXT DEFAULT 'production',
      update_policy TEXT DEFAULT 'manual',
      desired_version TEXT,
      installed_version TEXT,
      last_update_job TEXT,
      last_update_result TEXT,
      rack TEXT,
      ru TEXT,
      height TEXT,
      bmc_ip TEXT,
      lifecycle_state TEXT DEFAULT 'active',
      migration_state TEXT,
      in_inventory INTEGER DEFAULT 0,
      inventory_present INTEGER DEFAULT 0,
      canonical_hostname TEXT,
      detected_profile TEXT,
      detector_schema TEXT,
      detection_json TEXT,
      network_json TEXT,
      routes_json TEXT,
      capabilities_json TEXT,
      health_json TEXT,
      virt_json TEXT,
      inventory_state TEXT,
      identity_state TEXT,
      desired_profile TEXT,
      agent_bmc_ip TEXT,
      bmc_ip_source TEXT,
      bmc_ip_detected_at TEXT,
      canonical_id TEXT,
      last_reconciled_at TEXT,
      created_at TEXT,
      updated_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_assets_agent ON assets(agent_id)",
    "CREATE INDEX IF NOT EXISTS idx_assets_cluster ON assets(cluster)",
    "CREATE INDEX IF NOT EXISTS idx_assets_status ON assets(status)",
    "CREATE TABLE IF NOT EXISTS aliases (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      alias TEXT NOT NULL,
      asset_id TEXT NOT NULL REFERENCES assets(asset_id)
        ON DELETE CASCADE,
      kind TEXT,
      interface TEXT,
      source TEXT,
      confidence TEXT DEFAULT 'discovered',
      verified INTEGER DEFAULT 0,
      active INTEGER DEFAULT 1,
      first_seen TEXT,
      last_seen TEXT,
      created_at TEXT
    )",
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_aliases_active
       ON aliases(alias) WHERE active = 1",
    "CREATE INDEX IF NOT EXISTS idx_aliases_asset ON aliases(asset_id)",
    "CREATE INDEX IF NOT EXISTS idx_aliases_kind ON aliases(kind, active)",
    # Append-only temporal inventory: every current-state change closes the
    # open row (valid_to) and inserts a new one (valid_to NULL).  Time
    # Machine reconstructs state at a timestamp by selecting the row whose
    # [valid_from, valid_to) window contains it.
    "CREATE TABLE IF NOT EXISTS asset_history (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      asset_id TEXT NOT NULL,
      valid_from TEXT NOT NULL,
      valid_to TEXT,
      hostname TEXT,
      rack TEXT,
      ru TEXT,
      height TEXT,
      profile TEXT,
      bmc_ip TEXT,
      lifecycle_state TEXT,
      change_type TEXT,
      changed_by TEXT,
      job_id TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_asset_history_asset
       ON asset_history(asset_id, valid_from)",
    "CREATE INDEX IF NOT EXISTS idx_asset_history_time
       ON asset_history(valid_from, valid_to)",
    # Temporal invariant: at most ONE open row (valid_to IS NULL) per asset.
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_asset_history_open
       ON asset_history(asset_id) WHERE valid_to IS NULL",
    # Hot-path heartbeats land via cops-api's native sqlite path; payloads
    # whose identity fields changed are queued here for the deep merge,
    # drained once per refresh cycle by cops_agent_heartbeat_drain().
    "CREATE TABLE IF NOT EXISTS heartbeat_queue (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      payload TEXT NOT NULL,
      queued_at TEXT NOT NULL
    )",
    "CREATE TABLE IF NOT EXISTS provenance (
      asset_id TEXT NOT NULL REFERENCES assets(asset_id)
        ON DELETE CASCADE,
      field TEXT NOT NULL,
      value TEXT,
      source TEXT,
      confidence TEXT,
      observed_at TEXT,
      PRIMARY KEY (asset_id, field)
    )",
    "CREATE TABLE IF NOT EXISTS enrollment_tokens (
      token_hash TEXT PRIMARY KEY,
      profile TEXT,
      created_by TEXT,
      created_at TEXT,
      expires_at TEXT,
      used_at TEXT,
      asset_id TEXT,
      note TEXT,
      max_uses INTEGER DEFAULT 1,
      use_count INTEGER DEFAULT 0,
      bootstrap_job TEXT
    )",
    "CREATE TABLE IF NOT EXISTS repo_keys (
      key_hash TEXT PRIMARY KEY,
      note TEXT,
      created_by TEXT,
      created_at TEXT,
      expires_at TEXT,
      revoked INTEGER DEFAULT 0
    )",
    "CREATE TABLE IF NOT EXISTS update_jobs (
      job_id TEXT PRIMARY KEY,
      asset_id TEXT NOT NULL,
      requested_by TEXT,
      desired_version TEXT,
      channel TEXT,
      state TEXT DEFAULT 'QUEUED',
      detail TEXT,
      request_id TEXT,
      parent_id TEXT,
      group_id TEXT,
      attempt INTEGER DEFAULT 1,
      error_code TEXT,
      preflight_json TEXT,
      created_at TEXT,
      dispatched_at TEXT,
      finished_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_update_jobs_asset ON update_jobs(asset_id)",
    "CREATE INDEX IF NOT EXISTS idx_update_jobs_parent ON update_jobs(parent_id)",
    "CREATE TABLE IF NOT EXISTS releases (
      version TEXT PRIMARY KEY,
      channel TEXT,
      notes TEXT,
      state TEXT DEFAULT 'AVAILABLE',
      registered_by TEXT,
      registered_at TEXT
    )",
    # One-command install sessions: a bst-* token authorizes exactly one
    # bootstrap job — claim (short-lived repo+enr creds), progress posts,
    # then consumed at enrollment.  Hash-only storage; the raw token is
    # shown once in the generated command and never persisted.
    "CREATE TABLE IF NOT EXISTS bootstrap_tokens (
      token_hash TEXT PRIMARY KEY,
      job_id TEXT NOT NULL,
      asset_id TEXT,
      hostname TEXT,
      role TEXT,
      agent_version TEXT,
      created_by TEXT,
      created_at TEXT,
      expires_at TEXT,
      claimed_at TEXT,
      used_at TEXT,
      consumed INTEGER DEFAULT 0,
      enr_token_hash TEXT,
      repo_key_hash TEXT,
      agent_id TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_bootstrap_job ON bootstrap_tokens(job_id)",
    # Identity reconciliation audit (BMC-IP canonical model): every
    # automatic identity-field correction to racks.csv lands here —
    # field, old/new value, source, reason.  Append-only.
    "CREATE TABLE IF NOT EXISTS identity_history (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      asset_id TEXT NOT NULL,
      changed_at TEXT NOT NULL,
      field TEXT NOT NULL,
      old_value TEXT,
      new_value TEXT,
      source TEXT,
      reason TEXT,
      job_id TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_identity_history_asset
       ON identity_history(asset_id, changed_at)",
    # Desired-vs-effective profile dispatch ledger — one row per
    # profile-apply operation (single or batch child).  Stages follow the
    # PROFILE_* lifecycle; group_id links a batch's children.
    "CREATE TABLE IF NOT EXISTS profile_jobs (
      job_id TEXT PRIMARY KEY,
      asset_id TEXT NOT NULL,
      requested_by TEXT,
      desired_profile TEXT,
      profile_mode TEXT,
      request_id TEXT,
      group_id TEXT,
      state TEXT DEFAULT 'PROFILE_QUEUED',
      detail TEXT,
      inventory_revision TEXT,
      created_at TEXT,
      dispatched_at TEXT,
      finished_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_profile_jobs_asset ON profile_jobs(asset_id)",
    "CREATE INDEX IF NOT EXISTS idx_profile_jobs_group ON profile_jobs(group_id)",
    # --- schema v9: queryable inventory read model + hot-path indexes ---
    # racks.csv stays the operator-authored desired state; inventory_rows
    # is its normalized SQLite projection so UI/API pages query indexed
    # rows instead of reparsing the CSV per request.  source_revision is
    # the racks.csv sha256 the row was refreshed from.
    "CREATE TABLE IF NOT EXISTS inventory_rows (
      row_id INTEGER PRIMARY KEY AUTOINCREMENT,
      asset_id TEXT,
      hostname TEXT,
      hostname_nat TEXT,
      bmc_ip TEXT,
      bmc_user TEXT,
      bmc_check TEXT,
      rack TEXT,
      ru TEXT,
      height TEXT,
      profile TEXT,
      cluster TEXT,
      source_revision TEXT,
      updated_at TEXT
    )",
    # v12: hostname is NOT an identity key — a duplicate hostname is a
    # display property and must never fail the projection.  The canonical
    # agent binding key is normalized bmc_ip, which IS unique among
    # BMC-bound rows.
    "CREATE INDEX IF NOT EXISTS idx_inventory_rows_host
       ON inventory_rows(hostname) WHERE hostname IS NOT NULL AND hostname != ''",
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_inventory_rows_bmc
       ON inventory_rows(bmc_ip) WHERE bmc_ip IS NOT NULL AND bmc_ip != ''",
    # Lookup companion: SQLite cannot imply the partial `!= ''` predicate
    # above from an equality query, so plain bmc_ip lookups need their own
    # index or they degrade to a table scan.
    "CREATE INDEX IF NOT EXISTS idx_inventory_rows_bmc_lookup
       ON inventory_rows(bmc_ip)",
    "CREATE INDEX IF NOT EXISTS idx_inventory_rows_rack
       ON inventory_rows(rack, ru)",
    "CREATE INDEX IF NOT EXISTS idx_inventory_rows_nat
       ON inventory_rows(hostname_nat)",
    # v14: projected asset binding — the placement EXISTS predicate
    # (cops_placement_exists_sql) and the per-row location lookup on
    # /api/v1/assets probe inventory_rows by asset_id once per asset;
    # without this index each probe was a full inventory_rows scan
    # (~170ms at 2k rows on placement=not_placed).  Plain index, not
    # partial — SQLite cannot imply `asset_id != ''` from an equality
    # probe (same reason idx_inventory_rows_bmc_lookup exists).
    "CREATE INDEX IF NOT EXISTS idx_inventory_rows_asset
       ON inventory_rows(asset_id)",
    # v14: the Active Inventory default sort is `_complete DESC,
    # hostname_nat, row_id` over the flattened inventory_rows subquery —
    # the expression index serves it directly (verified: SCAN ... USING
    # INDEX, no TEMP B-TREE) instead of sorting the full table per page.
    "CREATE INDEX IF NOT EXISTS idx_inventory_rows_complete
       ON inventory_rows(
         (CASE WHEN COALESCE(rack,'') != '' AND COALESCE(ru,'') != ''
               AND COALESCE(profile,'') != '' THEN 1 ELSE 0 END) DESC,
         hostname_nat, row_id)",
    # Hot-list indexes for the paginated read APIs (Part 45).
    "CREATE INDEX IF NOT EXISTS idx_assets_inventory_state
       ON assets(inventory_state)",
    "CREATE INDEX IF NOT EXISTS idx_assets_identity_state
       ON assets(identity_state)",
    "CREATE INDEX IF NOT EXISTS idx_assets_last_seen ON assets(last_seen)",
    "CREATE INDEX IF NOT EXISTS idx_assets_agent_bmc ON assets(agent_bmc_ip)",
    "CREATE INDEX IF NOT EXISTS idx_assets_desired_profile
       ON assets(desired_profile)",
    "CREATE INDEX IF NOT EXISTS idx_assets_rack ON assets(rack)",
    "CREATE INDEX IF NOT EXISTS idx_assets_canon_host
       ON assets(canonical_hostname)",
    "CREATE INDEX IF NOT EXISTS idx_assets_os_host
       ON assets(os_hostname)",
    "CREATE INDEX IF NOT EXISTS idx_profile_jobs_state
       ON profile_jobs(state, created_at)",
    "CREATE INDEX IF NOT EXISTS idx_profile_jobs_asset_time
       ON profile_jobs(asset_id, created_at)",
    "CREATE INDEX IF NOT EXISTS idx_identity_history_time
       ON identity_history(changed_at)"
  )
}

# Registry schema version.  Bump and add a numbered migration step below
# whenever the shape changes; init fails closed on any migration error so
# a half-upgraded registry is never silently used.
#   3 -> 4: update_jobs gains request_id/parent_id/attempt/error_code/
#           preflight_json (update attempt lineage + structured failure);
#           releases gains state (AVAILABLE gate for deployability).
#   4 -> 5: bootstrap_tokens (one-command install sessions) +
#           enrollment_tokens.bootstrap_job (binds the minted enr-* back
#           to its bootstrap job so enrollment consumes the session).
#   5 -> 6: update_jobs gains group_id — the fleet Update-All Jobs-tab
#           parent id, so every per-asset update in one dispatch renders
#           as children of that row.
#   6 -> 7: assets gains the Part J profile columns — profile_mode,
#           profile_source, profile_previous, detected_profile,
#           detector_schema, detection_json, network_json.  They were
#           added to ASSET_COLUMNS under v6 without a bump, so a v6-stamped
#           database skipped the additive sweep; this version re-runs it.
#   7 -> 8: BMC-IP canonical identity + not-placed-asset model.  assets gains
#           inventory_state/identity_state/desired_profile/agent_bmc_ip/
#           bmc_ip_source/bmc_ip_detected_at/canonical_id/
#           last_reconciled_at; new identity_history (audit of automatic
#           CSV identity writes) and profile_jobs (desired-vs-effective
#           profile dispatch ledger) tables.
#   8 -> 9: performance pass — inventory_rows read model (racks.csv stays
#           operator-authored; the table is its indexed SQLite projection
#           stamped with source_revision) plus hot-path indexes on
#           assets/profile_jobs/identity_history for the paginated APIs.
#   9 -> 10: inventory_rows gains hostname_nat (natural-order sort key),
#           bmc_user/bmc_check (displayed columns that were dropped by the
#           v9 projection), and idx_inventory_rows_nat for the paginated
#           Active Inventory query.
#  10 -> 11: identity-conflict retirement — the reconcile service is gone
#           and nothing writes identity_state='conflict' anymore; rows
#           stamped by the retired service would otherwise display
#           "Identity Conflict" forever and stay excluded from not-placed
#           scope.  Clear the marker once; live BMC collisions are now
#           audited sync diagnostics, not asset state.
#  11 -> 12: hostname uniqueness removed — inventory_rows.hostname drops
#           its UNIQUE index (duplicate hostnames are display data, never
#           a projection failure); normalized bmc_ip gains a partial
#           UNIQUE index as the canonical agent-bound inventory key.
#           Duplicate bmc_ip rows in a pre-v12 projection are collapsed
#           (first row wins) before the constraint is applied.
#  12 -> 13: update_jobs gains channel_override (fleet-planner per-asset
#           channel pin — additive column sweep).
#  13 -> 14: idx_inventory_rows_asset — the placement EXISTS predicate and
#           the assets-list location subquery probe inventory_rows by
#           asset_id per row; the index turns the correlated scan into an
#           indexed lookup.
COPS_REGISTRY_SCHEMA_VERSION <- 14L

# Schema statements split by phase: tables first (IF NOT EXISTS is safe on
# any vintage), then the destructive alias rebuild, THEN indexes — on a
# pre-hardening database the old alias-PK table can contain duplicate
# aliases, so the partial unique index only exists after the rebuild.
cops_registry_schema_tables <- function() {
  grep("^CREATE TABLE", cops_registry_schema(), value = TRUE)
}

cops_registry_schema_indexes <- function() {
  grep("^CREATE .*INDEX", cops_registry_schema(), value = TRUE)
}

cops_registry_init <- function(con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_registry_db()
  on.exit(if (own) cops_registry_close(con))
  cur <- tryCatch(
    DBI::dbGetQuery(con, "PRAGMA user_version")[[1L]],
    error = function(e) 0L)

  # Fast path: a database already stamped at this schema version needs no
  # work — the CREATE/ALTER sweep below is one-time migration, not
  # per-connection upkeep (each attempt takes a write lock).
  if (cur >= COPS_REGISTRY_SCHEMA_VERSION) return(invisible(TRUE))

  # 1) Tables (idempotent CREATE TABLE IF NOT EXISTS — raises on error).
  for (stmt in cops_registry_schema_tables()) DBI::dbExecute(con, stmt)

  # 2) Schema rebuild: pre-hardening databases have `alias TEXT PRIMARY
  # KEY`, which let a new claim silently steal an alias.  Rebuild into the
  # id-keyed schema (data preserved), where a partial unique index
  # guarantees at most one ACTIVE owner per alias while history rows
  # remain queryable.  Transactional — a failure rolls the rebuild back.
  a_sql <- tryCatch(DBI::dbGetQuery(con,
    "SELECT sql FROM sqlite_master WHERE type='table' AND name='aliases'")$sql,
    error = function(e) "")
  if (length(a_sql) && grepl("alias\\s+TEXT\\s+PRIMARY\\s+KEY", a_sql)) {
    DBI::dbWithTransaction(con, {
      DBI::dbExecute(con, "CREATE TABLE aliases_mig (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        alias TEXT NOT NULL,
        asset_id TEXT NOT NULL,
        kind TEXT, interface TEXT, source TEXT,
        confidence TEXT DEFAULT 'discovered',
        verified INTEGER DEFAULT 0, active INTEGER DEFAULT 1,
        first_seen TEXT, last_seen TEXT, created_at TEXT)")
      DBI::dbExecute(con, "INSERT INTO aliases_mig
        (alias, asset_id, kind, interface, source, confidence, verified,
         active, first_seen, last_seen, created_at)
        SELECT alias, asset_id, kind, interface, source, confidence,
               COALESCE(verified,0), COALESCE(active,1),
               COALESCE(first_seen,created_at), COALESCE(last_seen,created_at),
               created_at FROM aliases")
      DBI::dbExecute(con, "DROP TABLE aliases")
      DBI::dbExecute(con, "ALTER TABLE aliases_mig RENAME TO aliases")
    })
  }

  # 3) Additive column migrations: CREATE TABLE IF NOT EXISTS does not
  # upgrade databases created by an older schema, so add missing columns.
  # Errors propagate — a column we cannot add is a broken registry.
  cols <- tryCatch(DBI::dbGetQuery(con, "PRAGMA table_info(assets)")$name,
                   error = function(e) character(0))
  for (col in setdiff(ASSET_COLUMNS, c(cols, "asset_id"))) {
    type <- switch(col,
      ssh_port = "INTEGER",
      "TEXT")
    DBI::dbExecute(con, sprintf("ALTER TABLE assets ADD COLUMN %s %s",
                                col, type))
  }
  # Same additive pattern for enrollment_tokens (bulk-install tokens;
  # bootstrap_job links a bootstrap-minted enr-* back to its install job
  # so a successful enroll consumes the bootstrap session — schema v5).
  tcols <- tryCatch(DBI::dbGetQuery(
    con, "PRAGMA table_info(enrollment_tokens)")$name,
    error = function(e) character(0))
  for (tc in c("max_uses INTEGER DEFAULT 1", "use_count INTEGER DEFAULT 0",
               "bootstrap_job TEXT")) {
    cname <- strsplit(tc, " ")[[1L]][1L]
    if (!(cname %in% tcols)) {
      DBI::dbExecute(con, sprintf(
        "ALTER TABLE enrollment_tokens ADD COLUMN %s", tc))
    }
  }
  # Same additive pattern for aliases (kinded route model).
  acols <- tryCatch(DBI::dbGetQuery(
    con, "PRAGMA table_info(aliases)")$name, error = function(e) character(0))
  for (ac in c("kind TEXT", "interface TEXT", "verified INTEGER DEFAULT 0",
               "active INTEGER DEFAULT 1", "first_seen TEXT",
               "last_seen TEXT")) {
    cname <- strsplit(ac, " ")[[1L]][1L]
    if (!(cname %in% acols)) {
      DBI::dbExecute(con, sprintf("ALTER TABLE aliases ADD COLUMN %s", ac))
    }
  }
  # Backfill alias kind/first_seen for rows created before the kinded model.
  DBI::dbExecute(con,
    "UPDATE aliases SET first_seen = created_at WHERE first_seen IS NULL")
  DBI::dbExecute(con,
    "UPDATE aliases SET last_seen = created_at WHERE last_seen IS NULL")

  # Same additive pattern for inventory_rows (v10): the natural-sort key
  # and the BMC metadata columns the Active Inventory table renders.
  icols <- tryCatch(DBI::dbGetQuery(
    con, "PRAGMA table_info(inventory_rows)")$name,
    error = function(e) character(0))
  for (ic in c("hostname_nat TEXT", "bmc_user TEXT", "bmc_check TEXT")) {
    cname <- strsplit(ic, " ")[[1L]][1L]
    if (!(cname %in% icols)) {
      DBI::dbExecute(con, sprintf(
        "ALTER TABLE inventory_rows ADD COLUMN %s", ic))
    }
  }
  # Same additive pattern for update_jobs (attempt lineage + structured
  # errors, schema v4) and releases (AVAILABLE deployability gate).
  ucols <- tryCatch(DBI::dbGetQuery(
    con, "PRAGMA table_info(update_jobs)")$name, error = function(e) character(0))
  for (uc in c("request_id TEXT", "parent_id TEXT", "group_id TEXT",
               "attempt INTEGER DEFAULT 1", "error_code TEXT",
               "preflight_json TEXT",
               "channel_override INTEGER DEFAULT 0")) {
    cname <- strsplit(uc, " ")[[1L]][1L]
    if (!(cname %in% ucols)) {
      DBI::dbExecute(con, sprintf("ALTER TABLE update_jobs ADD COLUMN %s", uc))
    }
  }
  # A request_id was implicit in job_id on pre-v4 rows — keep it explicit.
  DBI::dbExecute(con,
    "UPDATE update_jobs SET request_id = job_id WHERE request_id IS NULL")
  DBI::dbExecute(con,
    "UPDATE update_jobs SET parent_id = job_id WHERE parent_id IS NULL")
  DBI::dbExecute(con,
    "UPDATE update_jobs SET attempt = 1 WHERE attempt IS NULL")
  rcols <- tryCatch(DBI::dbGetQuery(
    con, "PRAGMA table_info(releases)")$name, error = function(e) character(0))
  if (!("state" %in% rcols)) {
    DBI::dbExecute(con,
      "ALTER TABLE releases ADD COLUMN state TEXT DEFAULT 'AVAILABLE'")
    DBI::dbExecute(con,
      "UPDATE releases SET state = 'AVAILABLE' WHERE state IS NULL")
  }

  # v11: retire persisted identity-conflict markers — no writer remains;
  # a stale 'conflict' would pin the asset in a dead state forever.
  if ("identity_state" %in% cols) {
    DBI::dbExecute(con,
      "UPDATE assets SET identity_state = ''
         WHERE COALESCE(identity_state,'') = 'conflict'")
  }
  DBI::dbExecute(con,
    "UPDATE assets SET status = 'healthy'
       WHERE COALESCE(status,'') = 'identity_conflict'")

  # v12: swap the hostname UNIQUE index for a plain index and enforce
  # normalized-BMC uniqueness instead.  inventory_rows is a projection —
  # duplicate-BMC leftovers are collapsed (lowest row_id survives) before
  # the constraint is applied so the migration can never fail on
  # pre-existing data.  Drops precede the schema index sweep, which
  # recreates both indexes in their v12 form.
  if (cur < 12L) {
    DBI::dbWithTransaction(con, {
      DBI::dbExecute(con, "DROP INDEX IF EXISTS idx_inventory_rows_host")
      DBI::dbExecute(con, "DROP INDEX IF EXISTS idx_inventory_rows_bmc")
      DBI::dbExecute(con,
        "DELETE FROM inventory_rows WHERE row_id NOT IN (
           SELECT MIN(row_id) FROM inventory_rows
            WHERE bmc_ip IS NOT NULL AND bmc_ip != ''
            GROUP BY bmc_ip)
           AND bmc_ip IS NOT NULL AND bmc_ip != ''")
      DBI::dbExecute(con,
        "CREATE INDEX IF NOT EXISTS idx_inventory_rows_host
           ON inventory_rows(hostname)
           WHERE hostname IS NOT NULL AND hostname != ''")
      DBI::dbExecute(con,
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_inventory_rows_bmc
           ON inventory_rows(bmc_ip)
           WHERE bmc_ip IS NOT NULL AND bmc_ip != ''")
      DBI::dbExecute(con,
        "CREATE INDEX IF NOT EXISTS idx_inventory_rows_bmc_lookup
           ON inventory_rows(bmc_ip)")
    })
  }

  # 4) Indexes — LAST.  They must come after the alias rebuild AND the
  # additive column migrations: on a pre-v4 database update_jobs has no
  # parent_id yet, so creating idx_update_jobs_parent earlier aborts init
  # with "no such column" (the live crash this ordering fixes).
  for (stmt in cops_registry_schema_indexes()) DBI::dbExecute(con, stmt)

  if (cur < COPS_REGISTRY_SCHEMA_VERSION) {
    DBI::dbExecute(con, sprintf("PRAGMA user_version = %d",
                                COPS_REGISTRY_SCHEMA_VERSION))
  }
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

cops_registry_now <- function() {
  # Millisecond precision — temporal history windows (valid_from/valid_to)
  # must order correctly for changes written inside the same second.
  format(Sys.time(), "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
}

cops_registry_str <- function(x) {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v)) return(NA_character_)
  v
}

cops_registry_exec <- function(con, sql, params = list()) {
  if (length(params) == 0L) return(DBI::dbExecute(con, sql))
  DBI::dbExecute(con, sql, params = unname(params))
}

cops_registry_query <- function(con, sql, params = list()) {
  if (length(params) == 0L) return(DBI::dbGetQuery(con, sql))
  DBI::dbGetQuery(con, sql, params = unname(params))
}

#' Generate a stable internal asset id.
cops_asset_new_id <- function(seed = NULL) {
  if (!is.null(seed) && nzchar(seed)) {
    return(paste0("node-", substr(cops_registry_sha256(seed), 1L, 8L)))
  }
  paste0("node-", substr(cops_registry_sha256(
    paste0(runif(1L), Sys.time(), Sys.getpid())), 1L, 8L))
}

#' Canonical form for a BMC address, or NA when the value is not a usable
#' unique identity (malformed, unspecified 0.0.0.0/::, or loopback — none
#' of those identify one physical BMC).  This is THE canonical Agent <->
#' inventory reconciliation key: never compare raw unnormalized strings.
#'
#' IPv4: strict dotted-quad, octets 0-255, canonical no-leading-zero form.
#' IPv6: lowercase full expansion (8 hextets, no compression) so lexical
#' equality is exact identity equality; brackets and zone ids stripped;
#' TRUE for a usable canonical BMC identity.
cops_bmc_ip_ok <- function(ip) !is.na(cops_bmc_ip_normalize(ip))

cops_registry_sha256 <- function(text) {
  if (requireNamespace("openssl", quietly = TRUE)) {
    return(as.character(openssl::sha256(charToRaw(text))))
  }
  tmp <- tempfile()
  on.exit(unlink(tmp), add = TRUE)
  writeLines(text, tmp, useBytes = TRUE)
  out <- tryCatch(
    system2("sha256sum", tmp, stdout = TRUE, stderr = FALSE),
    error = function(e) "")
  sub("\\s+.*$", "", out[1L])
}

ASSET_COLUMNS <- c(
  "asset_id", "agent_id", "inventory_name", "os_hostname", "fqdn",
  "ssh_host", "ssh_port", "cluster", "slurm_name", "slurm_hostname",
  "slurm_addr", "profile", "physical_profile", "machine_id_hash",
  "product_uuid", "serial",
  "agent_version", "api_version", "schema_version", "build_sha",
  "certificate_serial", "certificate_expiry", "certificate_fingerprint",
  "status", "last_seen", "last_identity_refresh", "last_snapshot",
  "update_channel", "update_policy", "desired_version",
  "installed_version", "last_update_job", "last_update_result",
  "rack", "ru", "height", "bmc_ip", "lifecycle_state", "migration_state",
  "in_inventory", "inventory_present", "canonical_hostname",
  "agent_uptime_s",
  "detected_profile", "detector_schema", "detection_json", "network_json",
  "profile_mode", "profile_source", "profile_previous",
  "routes_json", "capabilities_json", "health_json", "virt_json",
  "inventory_state", "identity_state", "desired_profile",
  "agent_bmc_ip", "bmc_ip_source", "bmc_ip_detected_at",
  "canonical_id", "last_reconciled_at",
  "created_at", "updated_at")

#' Insert or update an asset record.  Only supplied (non-NULL) fields are
#' written — never blindly overwrite an administrator-set value with NULL.
cops_registry_upsert_asset <- function(fields, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  asset_id <- cops_registry_str(fields$asset_id)
  if (is.na(asset_id)) stop("asset_id is required", call. = FALSE)
  existing <- cops_registry_query(
    con, "SELECT asset_id FROM assets WHERE asset_id = ?",
    list(asset_id))
  now <- cops_registry_now()
  fields$updated_at <- now
  if (nrow(existing) == 0L) {
    fields$created_at <- now
    cols <- intersect(names(fields), ASSET_COLUMNS)
    vals <- lapply(cols, function(k) {
      v <- fields[[k]]
      if (is.list(v)) jsonlite::toJSON(v, auto_unbox = TRUE) else
        cops_registry_str(v)
    })
    sql <- sprintf("INSERT INTO assets (%s) VALUES (%s)",
                   paste(cols, collapse = ", "),
                   paste(rep("?", length(cols)), collapse = ", "))
    cops_registry_exec(con, sql, vals)
  } else {
    cols <- intersect(names(fields), ASSET_COLUMNS)
    cols <- setdiff(cols, "asset_id")
    cols <- cols[vapply(cols, function(k) !is.null(fields[[k]]),
                        logical(1))]
    if (length(cols)) {
      vals <- lapply(cols, function(k) {
        v <- fields[[k]]
        if (is.list(v)) jsonlite::toJSON(v, auto_unbox = TRUE) else
          cops_registry_str(v)
      })
      sql <- sprintf("UPDATE assets SET %s WHERE asset_id = ?",
                     paste(sprintf("%s = ?", cols), collapse = ", "))
      cops_registry_exec(con, sql, c(vals, list(asset_id)))
    }
  }
  # Live-truth trigger: identity fields an agent owns in racks.csv changed —
  # mark the canonical file dirty (coalesced by cops_inventory_live_sync).
  if (exists("cops_inventory_live_dirty", mode = "function") &&
      any(c("agent_bmc_ip", "os_hostname", "profile", "status") %in%
          intersect(names(fields), ASSET_COLUMNS))) {
    tryCatch(cops_inventory_live_dirty(), error = function(e) NULL)
  }
  # Asset name fields feed the bulk alias->canonical-name maps used by
  # cops_registry_canonical_names; drop the window so writes resolve now.
  if (exists("cops_registry_name_maps_invalidate", mode = "function")) {
    tryCatch(cops_registry_name_maps_invalidate(), error = function(e) NULL)
  }
  invisible(asset_id)
}

cops_registry_get_asset <- function(asset_id, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(
    con, "SELECT * FROM assets WHERE asset_id = ?", list(asset_id))
  if (nrow(df) == 0L) return(NULL)
  as.list(df[1L, , drop = FALSE])
}

cops_registry_find_asset <- function(field, value, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (!field %in% ASSET_COLUMNS) return(NULL)
  df <- cops_registry_query(
    con, sprintf("SELECT * FROM assets WHERE %s = ?", field), list(value))
  if (nrow(df) == 0L) return(NULL)
  lapply(seq_len(nrow(df)), function(i) as.list(df[i, , drop = FALSE]))
}

cops_registry_list_assets <- function(status = NULL, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (!is.null(status)) {
    cops_registry_query(con,
      "SELECT * FROM assets WHERE status = ? ORDER BY inventory_name",
      list(status))
  } else {
    cops_registry_query(con,
      "SELECT * FROM assets ORDER BY inventory_name")
  }
}

# ---------------------------------------------------------------------------
# Aliases — many names, one asset
# ---------------------------------------------------------------------------

#' Register an alias/route for an asset.  `kind` classifies the alias
#' (os_hostname, fqdn, ip, nic_hostname, old_hostname, slurm_nodename,
#' slurm_nodehostname, slurm_nodeaddr, management, api_route); `interface`
#' records which NIC reported an IP alias.  Re-seeing an alias refreshes
#' last_seen and marks it active; the row is never deleted — old hostnames
#' stay queryable as inactive/history aliases.
cops_registry_add_alias <- function(asset_id, alias, source = "discovered",
                                    confidence = "discovered", con = NULL,
                                    kind = NULL, interface = NULL,
                                    verified = NULL, active = NULL) {
  alias <- tolower(trimws(cops_registry_str(alias) %||% ""))
  if (is.na(alias) || !nzchar(alias) || alias == "na")
    return(invisible(FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  now <- cops_registry_now()
  na1 <- function(x) { x <- cops_registry_str(x); if (is.na(x)) NA_character_ else x }
  kind <- if (is.null(kind)) cops_alias_guess_kind(alias) else na1(kind)
  interface <- na1(interface)
  verified <- if (is.null(verified))
    as.integer(confidence %in% c("authoritative", "verified", "locked"))
  else as.integer(verified)
  # Old hostnames are history, never live routes.
  if (is.null(active))
    active <- if (identical(kind, "old_hostname")) 0L else 1L
  active <- as.integer(active)

  rows <- cops_registry_query(con,
    "SELECT id, asset_id, active FROM aliases WHERE alias = ?", list(alias))
  own_rows <- rows[rows$asset_id == asset_id, , drop = FALSE]
  active_row <- rows[rows$active == 1L, , drop = FALSE]

  insert_row <- function(act) {
    cops_registry_exec(con,
      "INSERT INTO aliases
         (alias, asset_id, kind, interface, source, confidence, verified,
          active, first_seen, last_seen, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      list(alias, asset_id, kind, interface, source, confidence, verified,
           act, now, now, now))
  }
  # Any successful write changes alias->canonical resolution; drop the bulk
  # name-map window so the new name resolves immediately.
  commit_ok <- function() {
    if (exists("cops_registry_name_maps_invalidate", mode = "function"))
      tryCatch(cops_registry_name_maps_invalidate(), error = function(e) NULL)
    invisible(TRUE)
  }

  if (nrow(active_row) && active_row$asset_id[1] != asset_id) {
    # Another asset holds the ACTIVE alias.  Strong evidence transfers
    # ownership (old row goes inactive + journaled); weak evidence is
    # recorded as an inactive claim only — never a silent steal.
    strong <- verified == 1L ||
      confidence %in% c("authoritative", "verified", "locked")
    if (strong) {
      prev_owner <- active_row$asset_id[1]
      cops_registry_exec(con,
        "UPDATE aliases SET active = 0, last_seen = ? WHERE id = ?",
        list(now, active_row$id[1]))
      insert_row(active)
      if (exists("cops_asset_history_write", mode = "function"))
        tryCatch(cops_asset_history_write(asset_id, "alias_transferred",
        state = list(hostname = alias),
        changed_by = source, con = con), error = function(e) NULL)
      if (exists("cops_asset_history_write", mode = "function"))
        tryCatch(cops_asset_history_write(prev_owner, "alias_released",
        state = list(hostname = alias),
        changed_by = source, con = con), error = function(e) NULL)
    } else {
      insert_row(0L)
    }
    return(commit_ok())
  }

  if (nrow(own_rows)) {
    # Same asset already claims this alias — refresh; reactivate only when
    # no other asset holds the active row.
    can_activate <- active == 1L &&
      (!nrow(active_row) || active_row$asset_id[1] == asset_id)
    own_active <- own_rows[own_rows$active == 1L, , drop = FALSE]
    if (can_activate && !nrow(own_active)) {
      # Only an inactive historical claim exists — insert a fresh active
      # row rather than resurrecting the historical one.
      insert_row(1L)
      return(commit_ok())
    }
    # Only the currently-active own row may be reactivated — an asset can
    # hold inactive historical rows for the same alias, and promoting them
    # would collide on the one-active-alias invariant.
    cops_registry_exec(con,
      "UPDATE aliases SET kind = ?, source = ?, confidence = ?,
         verified = MAX(verified, ?), last_seen = ?,
         active = CASE WHEN ? THEN 1 ELSE active END
       WHERE alias = ? AND asset_id = ? AND (active = 1 OR ? = 0)",
      list(kind, source, confidence, verified, now,
           as.integer(can_activate), alias, asset_id,
           as.integer(can_activate)))
    return(commit_ok())
  }

  insert_row(active)
  commit_ok()
}

#' Kind heuristic for legacy alias rows: numeric IP -> ip, dotted -> fqdn,
#' else hostname-ish.
cops_alias_guess_kind <- function(alias) {
  a <- as.character(alias %||% "")
  if (grepl("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", a)) return("ip")
  if (grepl("\\.", a)) return("fqdn")
  "os_hostname"
}

#' Deactivate an alias without deleting it (keeps history resolvable).
cops_registry_deactivate_alias <- function(alias, con = NULL) {
  alias <- tolower(trimws(cops_registry_str(alias) %||% ""))
  if (!nzchar(alias)) return(invisible(FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_registry_exec(con,
    "UPDATE aliases SET active = 0, last_seen = ? WHERE alias = ?",
    list(cops_registry_now(), alias))
  if (exists("cops_registry_name_maps_invalidate", mode = "function"))
    tryCatch(cops_registry_name_maps_invalidate(), error = function(e) NULL)
  invisible(TRUE)
}

cops_registry_alias_lookup <- function(alias, con = NULL) {
  alias <- tolower(trimws(cops_registry_str(alias) %||% ""))
  if (!nzchar(alias)) return(NULL)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  # Inactive rows are history only — they must never resolve a name to an
  # asset (auto-correlation by a dead hostname would rebind it silently).
  df <- cops_registry_query(
    con, "SELECT asset_id, source, confidence, active, last_seen
          FROM aliases WHERE alias = ? AND active = 1
          ORDER BY last_seen DESC", list(alias))
  if (nrow(df) == 0L) return(NULL)
  as.list(df[1L, ])
}

cops_registry_aliases_for <- function(asset_id, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(
    con, "SELECT alias, kind, interface, source, confidence, verified,
                 active, first_seen, last_seen
          FROM aliases WHERE asset_id = ? ORDER BY alias", list(asset_id))
  df
}

#' Every known name/alias mapped to its asset status — the route-state
#' authority for the agent collector.  A name may be used as an agent API
#' target only when its asset holds an enrolled (non-pending, non-inventory,
#' non-slurm-only) identity; pending assets report enrollment_pending and
#' names with no asset at all report identity_unresolved.
cops_registry_name_states <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(con,
    "SELECT a.alias AS name, s.status AS status FROM aliases a
       JOIN assets s ON s.asset_id = a.asset_id
      UNION
     SELECT s.inventory_name AS name, s.status FROM assets s")
  if (is.null(df) || !nrow(df)) return(setNames(character(0), character(0)))
  stats <- tolower(as.character(df$status))
  names(stats) <- tolower(as.character(df$name))
  stats[!is.na(names(stats))]
}

#' Every name (inventory name + aliases) belonging to an enrolled asset —
#' i.e. one that completed enrollment and serves HTTPS-only on the agent
#' port.  Retained for callers that need the simple enrolled-name set; the
#' collector itself uses cops_registry_name_states() for the full
#' enrolled/pending/unknown decision.
cops_registry_enrolled_names <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(con,
    "SELECT a.alias FROM aliases a
       JOIN assets s ON s.asset_id = a.asset_id
      WHERE s.status NOT IN ('enrollment_pending','inventory_only','slurm_only')
      UNION
     SELECT s.inventory_name FROM assets s
      WHERE s.status NOT IN ('enrollment_pending','inventory_only','slurm_only')")
  unique(tolower(df$alias))
}

# ---------------------------------------------------------------------------
# Provenance — where each durable fact came from
# ---------------------------------------------------------------------------

cops_registry_provenance_set <- function(asset_id, field, value, source,
                                         confidence = "discovered",
                                         con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_registry_exec(con,
    "INSERT INTO provenance (asset_id, field, value, source, confidence,
                             observed_at)
     VALUES (?, ?, ?, ?, ?, ?)
     ON CONFLICT(asset_id, field) DO UPDATE SET
       value = excluded.value,
       source = excluded.source,
       confidence = excluded.confidence,
       observed_at = excluded.observed_at",
    list(asset_id, field, cops_registry_str(value), source, confidence,
         cops_registry_now()))
  invisible(TRUE)
}

cops_registry_provenance_get <- function(asset_id, field = NULL, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (is.null(field)) {
    cops_registry_query(con,
      "SELECT field, value, source, confidence, observed_at FROM provenance
       WHERE asset_id = ? ORDER BY field", list(asset_id))
  } else {
    df <- cops_registry_query(con,
      "SELECT field, value, source, confidence, observed_at FROM provenance
       WHERE asset_id = ? AND field = ?", list(asset_id, field))
    if (nrow(df) == 0L) NULL else as.list(df[1L, ])
  }
}


#' Parse registry timestamps — accepts both second and millisecond forms.
cops_registry_time <- function(x) {
  x <- cops_registry_str(x)
  if (is.na(x) || !nzchar(x)) return(as.POSIXct(NA))
  suppressWarnings(tryCatch(as.POSIXct(x, tz = "UTC",
    tryFormats = c("%Y-%m-%dT%H:%M:%OSZ", "%Y-%m-%dT%H:%M:%SZ",
                   "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%S")),
    error = function(e) as.POSIXct(NA)))
}


# --- Placement truth ----------------------------------------------------------
#
# The ONE placement predicate for the whole system
# (.agents/skills/cops-placement-truth).  Placement authority is the
# normalized `inventory_rows` read model — the racks.csv projection.
# `assets.inventory_state`/`in_inventory`/`inventory_present`/`rack`/`ru`
# are cached derivatives written by reconciliation; readers must never
# treat them as authoritative.

#' Content revision of an inventory file (sha256 of bytes), "" when absent.
cops_inventory_revision <- function(path) {
  if (!nzchar(path %||% "") || !cops_fs_exists(path)) return("")
  tryCatch({
    out <- system2("sha256sum", shQuote(path), stdout = TRUE, stderr = FALSE)
    sub("\\s+.*$", "", out[1L])
  }, error = function(e) "")
}

#' Keeps the per-request freshness check subprocess-free; identical
#' content rewrites reuse the cached revision.
.cops_inv_rev_cache <- new.env(parent = emptyenv())

cops_inventory_revision_fast <- function(path) {
  fi <- if (nzchar(path %||% "") && file.exists(path))
    file.info(path) else NULL
  stamp <- if (is.null(fi)) "missing" else
    sprintf("%s:%s", fi$mtime, fi$size)
  c <- .cops_inv_rev_cache
  if (identical(c$stamp, stamp) && !is.null(c$rev)) return(c$rev)
  rev <- cops_inventory_revision(path)
  c$stamp <- stamp; c$rev <- rev
  rev
}

#' Rebuild inventory_rows from racks.csv inside one short transaction.
#' Safe to call on every write; a refresh that sees an unchanged revision
#' is a no-op.  Returns the stored revision.
cops_inventory_rows_refresh <- function(path = NULL, con = NULL,
                                        force = FALSE) {
  path <- path %||% (if (exists("COPS_RACKS_PATH")) COPS_RACKS_PATH else "")
  rev <- cops_inventory_revision_fast(path)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cur <- tryCatch(DBI::dbGetQuery(con,
    "SELECT COALESCE(MAX(source_revision),'') r FROM inventory_rows")$r[1],
    error = function(e) "")
  if (!force && nzchar(rev) && identical(rev, cur)) return(invisible(rev))
  # Never wipe the projection when the frame builder is unavailable or
  # errors — a headless context without rack_config.R must degrade to the
  # last-good rows, not an empty table.
  frame <- if (exists("cops_inventory_frame", mode = "function"))
    tryCatch(cops_inventory_frame(path), error = function(e) NULL)
  else NULL
  if (is.null(frame) && nzchar(rev)) return(invisible(cur))
  if (!is.null(frame) && nrow(frame)) {
    # v12: normalized bmc_ip is a UNIQUE key in the projection.  A CSV
    # with duplicate BMC IPs must degrade to first-row-wins — never a
    # 500 on every inventory read.  Duplicate hostnames are legal data.
    nb <- vapply(frame$bmc_ip, function(x) {
      n <- cops_bmc_ip_normalize(x); if (is.na(n)) "" else n
    }, character(1))
    frame <- frame[!(nzchar(nb) & duplicated(nb)), , drop = FALSE]
  }
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, "DELETE FROM inventory_rows")
    if (!is.null(frame) && nrow(frame)) {
      # Batch insert — one prepared statement, column-wise params
      # (single implicit execute-many), not per-row commits.
      now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
      colv <- function(nm) {
        v <- frame[[nm]]
        if (is.null(v)) rep("", nrow(frame)) else as.character(v)
      }
      DBI::dbExecute(con,
        "INSERT INTO inventory_rows
           (hostname, hostname_nat, bmc_ip, bmc_user, bmc_check,
            rack, ru, height, profile, cluster,
            asset_id, source_revision, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        params = list(
          colv("hostname"),
          cops_natural_key(colv("hostname")),
          # Canonical BMC key — stored normalized so it joins exactly to
          # assets.agent_bmc_ip (already normalized at the store boundary).
          vapply(colv("bmc_ip"), function(x) {
            n <- cops_bmc_ip_normalize(x)
            if (is.na(n)) "" else n
          }, character(1)),
          colv("bmc_user"), colv("bmc_check"),
          colv("rack"), colv("ru"),
          colv("height"), colv("profile"), colv("cluster"),
          colv("agent_asset_id"),
          rep(rev, nrow(frame)), rep(now, nrow(frame))))
    }
  })
  invisible(rev)
}

#' SQL EXISTS fragment — TRUE when the aliased `assets` row has a valid
#' active placement in `inventory_rows`: non-empty rack AND non-empty ru,
#' bound through the canonical BMC inventory key — the projected
#' inventory_rows.asset_id (itself BMC-derived) or an exact normalized
#' bmc_ip equality against the asset's in-band agent_bmc_ip.  No
#' hostname/alias matching anywhere in inventory placement.
cops_placement_exists_sql <- function(a = "a") {
  sprintf(paste0(
    "EXISTS (SELECT 1 FROM inventory_rows i ",
    "WHERE COALESCE(TRIM(i.rack),'') != '' ",
    "AND COALESCE(TRIM(i.ru),'') != '' ",
    "AND (i.asset_id = %1$s.asset_id ",
    "OR (COALESCE(TRIM(i.bmc_ip),'') != '' AND ",
    "    COALESCE(TRIM(%1$s.agent_bmc_ip),'') != '' AND ",
    "    i.bmc_ip = %1$s.agent_bmc_ip)))"), a)
}

#' Authoritative placement read for one asset: the first valid
#' inventory_rows placement bound through the canonical BMC key
#' (projected asset_id or normalized bmc_ip equality).  Returns
#' list(rack, ru, height, hostname, row_id, bound_by) or NULL — never
#' invents rack/RU; an incomplete row is not a placement.
cops_asset_placement <- function(asset_id, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  asset_id <- cops_registry_str(asset_id)
  if (is.na(asset_id) || !nzchar(asset_id)) return(NULL)
  a <- cops_registry_get_asset(asset_id, con)
  if (is.null(a)) return(NULL)
  valid <- paste0("COALESCE(TRIM(rack),'') != '' ",
                  "AND COALESCE(TRIM(ru),'') != ''")
  row <- tryCatch(cops_registry_query(con, sprintf(paste0(
    "SELECT row_id, hostname, rack, ru, height FROM inventory_rows ",
    "WHERE asset_id = ? AND %s ORDER BY row_id LIMIT 1"), valid),
    params = list(asset_id)), error = function(e) NULL)
  bound_by <- "asset_id"
  if (is.null(row) || !nrow(row)) {
    nb <- cops_bmc_ip_normalize(a$agent_bmc_ip)
    if (!is.na(nb)) {
      row <- tryCatch(cops_registry_query(con, sprintf(paste0(
        "SELECT row_id, hostname, rack, ru, height FROM inventory_rows ",
        "WHERE bmc_ip = ? AND %s ORDER BY row_id LIMIT 1"), valid),
        params = list(nb)), error = function(e) NULL)
      bound_by <- "bmc_ip"
    }
  }
  if (is.null(row) || !nrow(row)) return(NULL)
  list(rack = cops_registry_str(row$rack[1]),
       ru = cops_registry_str(row$ru[1]),
       height = cops_registry_str(row$height[1]),
       hostname = cops_registry_str(row$hostname[1]),
       row_id = as.integer(row$row_id[1]),
       bound_by = bound_by)
}

#' The placement predicate: TRUE when the asset has a valid active
#' inventory placement (see cops_asset_placement).
cops_asset_is_racked <- function(asset_id, con = NULL) {
  !is.null(cops_asset_placement(asset_id, con))
}

# --- identity history (audit of automatic corrections) -----------------------

#' Append an identity-correction row.  Automatic racks.csv identity
#' mutations (live-truth hydration) land here — never silently mutate
#' identity.
cops_identity_history_write <- function(asset_id, field, old_value,
                                        new_value, source, reason,
                                        job_id = "", con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_registry_exec(con,
    paste0("INSERT INTO identity_history (asset_id, changed_at, field, ",
           "old_value, new_value, source, reason, job_id) ",
           "VALUES (?, ?, ?, ?, ?, ?, ?, ?)"),
    list(asset_id, cops_registry_now(), as.character(field),
         as.character(old_value %||% ""), as.character(new_value %||% ""),
         as.character(source), as.character(reason), as.character(job_id)))
  invisible(TRUE)
}

#' Recent identity-history rows for an asset (newest first).
cops_identity_history <- function(asset_id = NULL, limit = 200L,
                                  con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (!is.null(asset_id)) {
    return(cops_registry_query(con,
      paste0("SELECT * FROM identity_history WHERE asset_id = ? ",
             "ORDER BY id DESC LIMIT ?"), list(asset_id, as.integer(limit))))
  }
  cops_registry_query(con,
    "SELECT * FROM identity_history ORDER BY id DESC LIMIT ?",
    list(as.integer(limit)))
}
