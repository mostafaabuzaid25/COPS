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
  # need it.  COPS_REGISTRY_BUSY_MS raises the busy timeout for bulk import
  # paths that must wait out long collector write transactions.
  busy_ms <- suppressWarnings(as.integer(
    Sys.getenv("COPS_REGISTRY_BUSY_MS", "15000")))
  if (is.na(busy_ms) || busy_ms < 1000L) busy_ms <- 15000L
  cops_sqlite_open(cops_registry_path(), busy_ms = busy_ms,
                   foreign_keys = TRUE)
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
      bmc_user TEXT,
      bmc_check TEXT,
      asset_kind TEXT DEFAULT 'server',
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
      bmc_ip_assigned TEXT,
      bmc_ip_assigned_at TEXT,
      bmc_ip_assigned_by TEXT,
      bmc_ip_verified_at TEXT,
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
    # Opt-in telemetry push spool (COPS_AGENT_TELEMETRY_PUSH): cops-api
    # writes one row per accepted POST /api/v1/agents/telemetry record;
    # cops_agent_telemetry_drain() feeds each through
    # cops_process_raw_node_file() so the merge lease still owns publish.
    "CREATE TABLE IF NOT EXISTS telemetry_queue (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      payload TEXT NOT NULL,
      queued_at TEXT NOT NULL,
      attempts INTEGER NOT NULL DEFAULT 0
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
    # v15: the registry becomes the AUTHORITATIVE placement store.
    # rack_placements holds one row per placed asset; racks.csv is a
    # controlled export and inventory_rows is the DB-projection read model.
    # RU-span overlap is validated in R inside the write transaction
    # (cops_placement_conflicts) — SQLite cannot express a range overlap.
    "CREATE TABLE IF NOT EXISTS rack_placements (
      asset_id TEXT PRIMARY KEY REFERENCES assets(asset_id)
        ON DELETE CASCADE,
      rack TEXT NOT NULL,
      ru INTEGER NOT NULL,
      height INTEGER NOT NULL DEFAULT 1,
      placed_by TEXT,
      placed_at TEXT,
      updated_at TEXT,
      source TEXT)",
    "CREATE INDEX IF NOT EXISTS idx_rack_placements_rack
       ON rack_placements(rack, ru)",
    # Registered empty racks — the CSV's blank-hostname placeholder rows
    # (rack name + unit height, no device) have no asset to bind to, so
    # they live here and are synthesized into the inventory frame.
    "CREATE TABLE IF NOT EXISTS racks (
      rack TEXT PRIMARY KEY,
      height INTEGER,
      created_at TEXT,
      updated_at TEXT)",
    # v16: durable racks.csv export outbox.  Every committed placement
    # mutation inserts one pending row in the SAME transaction, so a
    # failed or crashed export is replayed by cops_csv_sync_process()
    # (the post-commit funnel drain, cops_inventory_maintenance(), or
    # `bin/cops-inventory-reconcile --sync`) instead of leaving the file
    # permanently stale.  Lifecycle: pending -> processing -> done |
    # failed; 'failed' and stale 'processing' rows are re-claimable —
    # retries persist across processes.  Processing is per-path
    # convergent: exporting the current placement truth satisfies every
    # queued event for that path, so event ordering is never load-
    # bearing.
    "CREATE TABLE IF NOT EXISTS csv_sync_events (
      id            INTEGER PRIMARY KEY AUTOINCREMENT,
      event_key     TEXT NOT NULL,
      path          TEXT NOT NULL,
      status        TEXT NOT NULL DEFAULT 'pending',
      attempts      INTEGER NOT NULL DEFAULT 0,
      last_error    TEXT,
      actor         TEXT,
      op            TEXT,
      created_at    TEXT NOT NULL,
      updated_at    TEXT NOT NULL,
      processed_at  TEXT)",
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_csv_sync_events_key
       ON csv_sync_events(event_key)",
    "CREATE INDEX IF NOT EXISTS idx_csv_sync_events_status
       ON csv_sync_events(status, path)",
    "CREATE INDEX IF NOT EXISTS idx_csv_sync_events_path
       ON csv_sync_events(path, created_at)",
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
    "CREATE INDEX IF NOT EXISTS idx_assets_bmc_assigned
       ON assets(bmc_ip_assigned)",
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
#  14 -> 15: canonical placement model.  rack_placements becomes the
#           authoritative placement store (racks.csv is an export);
#           assets gains asset_kind/bmc_user/bmc_check; lifecycle_state
#           vocabulary becomes discovered/commissioned/decommissioned;
#           the racks table keeps registered empty racks; inventory_rows
#           is re-projected from assets ⋈ rack_placements.
#  15 -> 16: canonical inventory addendum.  racks.csv loses the bmc_ip
#           column — the external contract is exactly hostname,KH,RU,H
#           and the operator's BMC address is no longer a file field.
#           assets gains the dedicated operator-assignment columns
#           bmc_ip_assigned / bmc_ip_assigned_at / bmc_ip_assigned_by /
#           bmc_ip_verified_at (backfilled from the pre-v16 bmc_ip, which
#           remains a mirror of the assignment; agent-reported data stays
#           on agent_bmc_ip), and csv_sync_events becomes the durable
#           outbox guaranteeing a committed placement change is followed
#           by a racks.csv export even when the post-commit write fails.
# v18 — one update channel.  The channel column stays for
#           schema/back-compat; nothing downstream branches on it.
COPS_REGISTRY_SCHEMA_VERSION <- 18L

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
  # per-connection upkeep (each attempt takes a write lock).  One
  # exception: a v15 stamp with an empty rack_placements while
  # inventory_rows still carries placed rows is a torn init (a process
  # sourced a half-applied schema — tables + stamp, no data migration);
  # fall through and let the v15 step repair it.
  if (cur >= COPS_REGISTRY_SCHEMA_VERSION) {
    torn <- cur == 15L && tryCatch({
      p <- as.integer(DBI::dbGetQuery(con,
        "SELECT COUNT(*) n FROM rack_placements")$n[1])
      placed <- as.integer(DBI::dbGetQuery(con, paste0(
        "SELECT COUNT(*) n FROM inventory_rows ",
        "WHERE COALESCE(TRIM(rack),'') != '' ",
        "AND COALESCE(TRIM(ru),'') != ''"))$n[1])
      p == 0L && placed > 0L
    }, error = function(e) FALSE)
    # v17 stamp without the recompute: assets still carrying a retired
    # classification (a version stamped before the migration body ran —
    # e.g. an init that crashed after the stamp, or data written by an
    # older binary) fall through so the v17 step repairs them.
    stale_prof <- cur >= 17L && tryCatch({
      retired <- if (exists("COPS_PROFILE_RETIRED")) COPS_PROFILE_RETIRED
        else c("vm-guest", "hypervisor", "generic")
      in_c <- paste(rep("?", length(retired)), collapse = ",")
      n <- as.integer(DBI::dbGetQuery(con, sprintf(
        paste0("SELECT COUNT(*) n FROM assets WHERE ",
               "lower(COALESCE(profile,'')) IN (%s) OR ",
               "lower(COALESCE(detected_profile,'')) IN (%s) OR ",
               "lower(COALESCE(desired_profile,'')) IN (%s)"),
        in_c, in_c, in_c),
        params = as.list(c(retired, retired, retired)))$n[1])
      n > 0L
    }, error = function(e) FALSE)
    if (!torn && !stale_prof) return(invisible(TRUE))
  }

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
      asset_kind = "TEXT DEFAULT 'server'",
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

  # v15: canonical placement model — migrate inventory_rows into
  # rack_placements + infra assets, then re-project the read model from
  # the database.  One transaction; a JSON report lands in
  # <lib_dir>/migrations/ on success.  Fail-closed like every step above.
  # The gate is self-healing: a database already stamped v15 whose
  # rack_placements is empty while inventory_rows still carries placed
  # rows (a torn init — e.g. a service that sourced a half-written file)
  # re-runs the data migration until placements exist.
  needs_v15 <- cur < 15L
  if (!needs_v15) {
    needs_v15 <- tryCatch({
      p <- as.integer(DBI::dbGetQuery(con,
        "SELECT COUNT(*) n FROM rack_placements")$n[1])
      placed <- as.integer(DBI::dbGetQuery(con, paste0(
        "SELECT COUNT(*) n FROM inventory_rows ",
        "WHERE COALESCE(TRIM(rack),'') != '' ",
        "AND COALESCE(TRIM(ru),'') != ''"))$n[1])
      p == 0L && placed > 0L
    }, error = function(e) FALSE)
  }
  if (needs_v15) {
    v15_rep <- cops_registry_migrate_v15(con)
  }

  # v16: operator BMC-assignment columns + csv_sync_events outbox.
  # Backfill promotes the pre-v16 operator bmc_ip into bmc_ip_assigned
  # (the agent-reported value already lives on agent_bmc_ip) and stamps
  # bmc_ip_verified_at where the two already agree; one pending outbox
  # event is queued so a pre-v16 file is rewritten to the 4-column
  # contract on the next drain — migration never writes the CSV itself.
  if (cur < 16L) {
    cops_registry_migrate_v16(con)
  }

  # v17: profile/virtualization separation.  `vm-guest`, `hypervisor` and
  # `generic` retired as canonical profiles — stored effective profiles
  # carrying them are recomputed: a valid detected_profile wins, else the
  # asset becomes `auto` (unresolved).  A locked override pinned to a
  # retired value is cleared to auto mode — a lock on nothing pins
  # nothing.  Virt evidence (virt_json) and history are untouched.
  # Self-healing gate (same shape as v15): a database already stamped v17
  # whose assets still carry a retired profile value re-runs the recompute
  # — a torn init or a version stamped by older code can never strand
  # retired classifications.
  needs_v17 <- cur < 17L
  if (!needs_v17) {
    needs_v17 <- tryCatch({
      retired <- if (exists("COPS_PROFILE_RETIRED")) COPS_PROFILE_RETIRED
        else c("vm-guest", "hypervisor", "generic")
      in_c <- paste(rep("?", length(retired)), collapse = ",")
      n <- as.integer(DBI::dbGetQuery(con, sprintf(
        paste0("SELECT COUNT(*) n FROM assets WHERE ",
               "lower(COALESCE(profile,'')) IN (%s) OR ",
               "lower(COALESCE(detected_profile,'')) IN (%s) OR ",
               "lower(COALESCE(desired_profile,'')) IN (%s)"),
        in_c, in_c, in_c),
        params = as.list(c(retired, retired, retired)))$n[1])
      n > 0L
    }, error = function(e) FALSE)
  }
  if (needs_v17) {
    cops_registry_migrate_v17(con)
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
  if (needs_v15 && exists("v15_rep") && !is.null(v15_rep)) {
    tryCatch(cops_registry_v15_report(v15_rep), error = function(e) NULL)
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
    # as.character() on this openssl build keeps the hash/sha256 class —
    # strip it so the value serializes (JSON) and compares as plain text.
    return(unclass(as.character(openssl::sha256(charToRaw(text)))))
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
  "rack", "ru", "height", "bmc_ip", "bmc_user", "bmc_check", "asset_kind",
  "lifecycle_state", "migration_state",
  "in_inventory", "inventory_present", "canonical_hostname",
  "agent_uptime_s",
  "detected_profile", "detector_schema", "detection_json", "network_json",
  "profile_mode", "profile_source", "profile_previous",
  "routes_json", "capabilities_json", "health_json", "virt_json",
  "inventory_state", "identity_state", "desired_profile",
  "agent_bmc_ip", "bmc_ip_source", "bmc_ip_detected_at",
  "bmc_ip_assigned", "bmc_ip_assigned_at", "bmc_ip_assigned_by",
  "bmc_ip_verified_at",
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

#' Rebuild inventory_rows from the canonical racks.csv — PRE-v15 shim.
#' Post-v15 the projection is built from assets ⋈ rack_placements; the
#' real implementation lives at the bottom of this file next to the v15
#' migration helpers.  This stub stays only so grep finds the history —
#' do not re-add a CSV projection here.
.cops_inventory_rows_refresh_csv_removed <- TRUE

#' SQL EXISTS fragment — TRUE when the aliased `assets` row has a valid
#' active placement in `inventory_rows`: non-empty rack AND non-empty ru,
#' bound through the canonical BMC inventory key — the projected
#' inventory_rows.asset_id (itself BMC-derived) or an exact normalized
#' bmc_ip equality against the asset's agent-reported agent_bmc_ip.  No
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

# ---------------------------------------------------------------------------
# v15 — canonical placement + lifecycle model
# ---------------------------------------------------------------------------
#
# The registry is the authoritative store for rack placement and lifecycle:
#
#   rack_placements   one row per placed asset (rack, ru, height) — RU is the
#                     TOP unit of the device: it occupies [ru-height+1, ru].
#   racks             registered rack names incl. empty racks (the CSV's
#                     blank-hostname placeholder rows live here).
#   assets            asset_kind ('server' agent-capable | 'infra' agent-less),
#                     bmc_user/bmc_check credentials display fields, and
#                     lifecycle_state: discovered (registered, unplaced),
#                     commissioned (placed), decommissioned (archived —
#                     never exported and never auto-placed).
#   inventory_rows    read model projected from assets ⋈ rack_placements
#                     (plus rack placeholder rows).  racks.csv is a
#                     controlled 4-column export — never a store.
#   csv_sync_events   durable racks.csv export outbox (v16): every
#                     committed placement mutation inserts one pending
#                     row in the same transaction; cops_csv_sync_process()
#                     drains it post-commit / from maintenance / from
#                     `bin/cops-inventory-reconcile --sync`.
#
# All placement writes go through cops_inventory_mutate() (lock -> DB frame
# -> mutate -> diff/apply -> project -> queue event -> drain export) or its
# targeted single-asset sibling cops_inventory_mutate_asset().

#' Derived inventory record for ONE asset — the same row shape
#' cops_inventory_frame_db() builds for every asset, computed for a
#' single canonical asset_id without hydrating the whole frame.  Used
#' by the targeted mutation fast path for record reads, expected-value
#' (revision) checks and post-write results.
.cops_inventory_record <- function(con, asset_id) {
  df <- cops_registry_query(con, "
    SELECT a.asset_id,
           COALESCE(NULLIF(a.inventory_name,''),
                    NULLIF(a.canonical_hostname,''),
                    NULLIF(a.os_hostname,''), '') hostname,
           COALESCE(a.canonical_hostname,'') canonical_hostname,
           COALESCE(a.os_hostname,'') os_hostname,
           COALESCE(a.inventory_name,'') inventory_name,
           COALESCE(p.rack,'') rack,
           COALESCE(CAST(p.ru AS TEXT),'') ru,
           COALESCE(CAST(p.height AS TEXT),'') height,
           COALESCE(a.profile,'') profile,
           COALESCE(NULLIF(a.bmc_ip_assigned,''),
                    NULLIF(a.agent_bmc_ip,''),
                    NULLIF(a.bmc_ip,''), '') bmc_ip,
           COALESCE(a.agent_bmc_ip,'') agent_bmc_ip,
           COALESCE(a.bmc_ip_assigned,'') bmc_ip_assigned,
           COALESCE(a.bmc_ip,'') bmc_ip_mirror,
           COALESCE(a.bmc_user,'') bmc_user,
           COALESCE(a.bmc_check,'') bmc_check,
           COALESCE(a.cluster,'') cluster,
           COALESCE(a.asset_kind,'server') asset_kind,
           COALESCE(a.lifecycle_state,'') lifecycle_state,
           COALESCE(a.agent_id,'') agent_id
      FROM assets a
      LEFT JOIN rack_placements p ON p.asset_id = a.asset_id
     WHERE a.asset_id = ?", list(asset_id))
  if (!nrow(df)) return(NULL)
  as.list(df[1L, , drop = FALSE])
}

#' Content-token for one record — the expected-revision contract.  Two
#' records with the same operator-visible values carry the same token,
#' regardless of heartbeat/update timestamps.
cops_inventory_record_rev <- function(rec) {
  if (is.null(rec)) return("")
  fields <- vapply(
    c("hostname", "rack", "ru", "height", "profile", "bmc_ip",
      "bmc_user", "bmc_check", "lifecycle_state"),
    function(f) cops_or_dash(rec[[f]], ""), character(1))
  as.character(openssl::sha256(paste(fields, collapse = "\x1f")))
}

#' Targeted inventory_rows projection write for one asset — the
#' single-row analogue of cops_inventory_rows_refresh().  Applies the
#' same derivation (hostname coalesce, effective BMC, normalized BMC
#' key, natural-sort key, parked-lifecycle exclusion) to one row.
#' Returns FALSE when the write is not safely decidable per-row — a
#' normalized-BMC collision is resolved by frame order in the full
#' refresh, so the caller must fall back to a whole-frame rebuild —
#' and TRUE when the projection now reflects the asset.
.cops_inventory_row_upsert <- function(con, asset_id, now = NULL,
                                     audit = NULL) {
  now <- now %||% cops_registry_now()
  rec <- .cops_inventory_record(con, asset_id)
  parked <- is.null(rec) || !nzchar(rec$hostname) ||
    cops_registry_str(rec$lifecycle_state) %in% COPS_ASSET_LIFECYCLE_PARKED
  if (parked) {
    cops_registry_exec(con,
      "DELETE FROM inventory_rows WHERE asset_id = ?", list(asset_id))
    return(TRUE)
  }
  nb <- cops_bmc_ip_normalize(rec$bmc_ip)
  nb <- if (is.na(nb)) "" else nb
  if (nzchar(nb)) {
    clash <- cops_registry_query(con,
      "SELECT asset_id FROM inventory_rows
        WHERE bmc_ip = ? AND asset_id != ?", list(nb, asset_id))
    if (nrow(clash)) {
      if (!is.null(audit)) {
        tryCatch(audit("inventory_rows_project",
          "targeted upsert found shared normalized BMC; frame rebuild",
          context = paste(asset_id, nb)), error = function(e) NULL)
      }
      return(FALSE)
    }
  }
  rev <- cops_registry_query(con,
    "SELECT COALESCE(MAX(source_revision),'') r FROM inventory_rows")$r[1]
  cops_registry_exec(con,
    "DELETE FROM inventory_rows WHERE asset_id = ?", list(asset_id))
  cops_registry_exec(con,
    "INSERT INTO inventory_rows
       (hostname, hostname_nat, bmc_ip, bmc_user, bmc_check,
        rack, ru, height, profile, cluster, asset_id,
        source_revision, updated_at)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
    list(rec$hostname, cops_natural_key(rec$hostname), nb,
         rec$bmc_user, rec$bmc_check, rec$rack, rec$ru, rec$height,
         rec$profile, rec$cluster, asset_id, rev, now))
  TRUE
}

#' Asset lifecycle state: stored lifecycle_state reconciled against the
#' placement predicate — an asset with a placement is commissioned, a
#' decommissioned marker wins outright, anything else is discovered.
COPS_ASSET_LIFECYCLE <- c("discovered", "commissioned", "decommissioned")

# Stored lifecycle values that mean "parked — never placed, never
# exported": `decommissioned` is the v15 term; `retired`/`merged` are the
# pre-v15 spellings still written by cops_asset_retire()/merge flows and
# filtered on throughout read_models/agent_store.
COPS_ASSET_LIFECYCLE_PARKED <- c("decommissioned", "retired", "merged")

cops_asset_lifecycle <- function(asset_id, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  row <- cops_registry_query(con,
    "SELECT lifecycle_state FROM assets WHERE asset_id = ?",
    list(cops_registry_str(asset_id)))
  if (!nrow(row)) return(NA_character_)
  st <- tolower(cops_or_dash(row$lifecycle_state[1], ""))
  if (st %in% COPS_ASSET_LIFECYCLE_PARKED) return("decommissioned")
  placed <- nrow(cops_registry_query(con,
    "SELECT 1 FROM rack_placements WHERE asset_id = ? LIMIT 1",
    list(cops_registry_str(asset_id)))) > 0L
  if (placed) "commissioned" else "discovered"
}

#' Set an asset's lifecycle state — writes the column plus asset_history
#' and identity_history entries, matching how other transitions audit.
#' Decommissioning also clears any rack placement (a decommissioned asset
#' is never exported or auto-placed).
cops_asset_lifecycle_set <- function(asset_id, state, actor = "system",
                                     reason = "", con = NULL) {
  state <- tolower(cops_or_dash(state, ""))
  if (!state %in% COPS_ASSET_LIFECYCLE)
    stop("invalid lifecycle state: ", state, call. = FALSE)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  a <- cops_registry_get_asset(asset_id, con)
  if (is.null(a)) return(invisible(FALSE))
  now <- cops_registry_now()
  DBI::dbWithTransaction(con, {
    .cops_lifecycle_set_tx(con, asset_id, state, actor, reason, now, a)
  })
  # A decommission that deleted a placement queued a csv_sync_events row
  # in the same commit — drain it now so the export converges at once
  # (a failed write stays pending; the maintenance tick retries).
  if (identical(state, "decommissioned") &&
      exists("cops_csv_sync_process", mode = "function"))
    tryCatch(cops_csv_sync_process(NULL, allow_empty = TRUE),
             error = function(e) NULL)
  invisible(TRUE)
}

#' Assets whose BMC identity columns already claim `nb` (normalized).
#' One BMC address can never identify two physical devices — the
#' assignment path refuses collisions instead of letting the projection
#' dedupe them away silently.  Returns a data.frame of the conflicting
#' assets (empty when free).
cops_asset_bmc_conflicts <- function(nb, exclude_asset_id = NULL,
                                     con = NULL) {
  if (is.null(nb) || is.na(nb) || !nzchar(nb))
    return(data.frame(asset_id = character(0), hostname = character(0),
                      via = character(0), stringsAsFactors = FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  rows <- cops_registry_query(con,
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
            bmc_ip, bmc_ip_assigned, agent_bmc_ip FROM assets")
  if (!nrow(rows)) {
    return(data.frame(asset_id = character(0), hostname = character(0),
                      via = character(0), stringsAsFactors = FALSE))
  }
  if (!is.null(exclude_asset_id))
    rows <- rows[rows$asset_id != exclude_asset_id, , drop = FALSE]
  hits <- list()
  for (i in seq_len(nrow(rows))) {
    via <- character(0)
    if (identical(nb, cops_bmc_ip_normalize(
        cops_or_dash(rows$bmc_ip_assigned[i], "")))) via <- c(via, "assigned")
    if (identical(nb, cops_bmc_ip_normalize(
        cops_or_dash(rows$agent_bmc_ip[i], "")))) via <- c(via, "agent")
    if (identical(nb, cops_bmc_ip_normalize(
        cops_or_dash(rows$bmc_ip[i], "")))) via <- c(via, "inventory")
    if (length(via)) {
      hn <- cops_or_dash(rows$inventory_name[i],
          cops_or_dash(rows$canonical_hostname[i],
                       cops_or_dash(rows$os_hostname[i], "")))
      hits[[length(hits) + 1L]] <- data.frame(
        asset_id = rows$asset_id[i], hostname = hn,
        via = paste(via, collapse = "+"), stringsAsFactors = FALSE)
    }
  }
  if (length(hits)) do.call(rbind, hits) else
    data.frame(asset_id = character(0), hostname = character(0),
               via = character(0), stringsAsFactors = FALSE)
}

#' THE operator BMC-assignment path (schema v16).  `bmc_ip_assigned` is
#' the canonical operator-owned BMC address: audited on every change,
#' normalized through cops_bmc_ip_normalize, protected from
#' heartbeat/enrollment overwrites, and collision-free across
#' assigned/agent/legacy fields on OTHER assets.  `assets.bmc_ip`
#' mirrors the assignment for legacy readers — it is never written
#' independently anymore.  A blank `bmc_ip` clears the assignment.
#'
#' Verified marker: when the bound agent's reported agent_bmc_ip equals
#' the assignment, bmc_ip_verified_at is stamped; a differing (or
#' absent) agent report clears it.
#'
#' Authorization: `require_permission` (default TRUE) refuses actors
#' without the asset:bmc:manage capability.  Returns
#' list(ok, asset_id, bmc_ip, previous, verified, error, code,
#'      conflicts) — never throws on bad input.
cops_asset_bmc_assign <- function(asset_id, bmc_ip, actor = "operator",
                                  reason = "", con = NULL,
                                  require_permission = TRUE) {
  fail <- function(code, error, conflicts = NULL)
    list(ok = FALSE, asset_id = cops_registry_str(asset_id),
         bmc_ip = NA_character_, previous = NA_character_,
         verified = FALSE, error = error, code = code,
         conflicts = conflicts)
  asset_id <- cops_registry_str(asset_id)
  if (is.na(asset_id) || !nzchar(asset_id))
    return(fail("invalid_request", "asset_id is required"))
  if (isTRUE(require_permission)) {
    permitted <- if (exists("cops_actor_can", mode = "function"))
      isTRUE(cops_actor_can(actor, "asset:bmc:manage"))
    else if (exists("cops_is_permitted", mode = "function") &&
             exists("COPS_PERMISSIONS"))
      isTRUE(cops_is_permitted(actor, COPS_PERMISSIONS$asset.bmc.manage))
    else FALSE
    if (!permitted)
      return(fail("forbidden",
                  "asset:bmc:manage capability required"))
  }
  raw <- cops_or_dash(bmc_ip, "")
  nb <- cops_bmc_ip_normalize(raw)
  unassign <- !nzchar(trimws(raw))
  if (!unassign && is.na(nb))
    return(fail("invalid_address",
                sprintf("'%s' is not a valid BMC IP address", raw)))
  own <- is.null(con)
  if (own) {
    con <- tryCatch(cops_registry_db(), error = function(e) NULL)
    if (is.null(con))
      return(fail("unavailable", "registry unavailable"))
    tryCatch(cops_registry_init(con), error = function(e) NULL)
    on.exit(cops_registry_close(con))
  }
  a <- cops_registry_get_asset(asset_id, con)
  if (is.null(a))
    return(fail("not_found", sprintf("unknown asset %s", asset_id)))
  if (!unassign) {
    hits <- cops_asset_bmc_conflicts(nb, exclude_asset_id = asset_id,
                                     con = con)
    if (nrow(hits)) {
      return(fail("conflict", sprintf(
        "BMC %s is already claimed by %s (%s)", nb,
        paste(hits$hostname, collapse = ", "),
        paste(hits$via, collapse = ",")), conflicts = hits))
    }
  }
  now <- cops_registry_now()
  old <- cops_or_dash(a$bmc_ip_assigned, "")
  new_val <- if (unassign) "" else nb
  if (identical(old, new_val)) {
    ag <- cops_bmc_ip_normalize(cops_or_dash(a$agent_bmc_ip, ""))
    return(list(ok = TRUE, asset_id = asset_id, bmc_ip = new_val,
                previous = old,
                verified = !is.na(ag) && nzchar(new_val) &&
                  identical(ag, cops_bmc_ip_normalize(new_val)),
                error = "", code = "unchanged", conflicts = NULL))
  }
  txn <- tryCatch({
    DBI::dbWithTransaction(con, {
      if (unassign) {
        cops_registry_exec(con,
          "UPDATE assets SET bmc_ip_assigned = '', bmc_ip_assigned_at = '',
             bmc_ip_assigned_by = '', bmc_ip_verified_at = '',
             bmc_ip = '', updated_at = ?
           WHERE asset_id = ?", list(now, asset_id))
      } else {
        # verified = the bound agent already reports this address.
        cops_registry_exec(con,
          "UPDATE assets SET bmc_ip_assigned = ?, bmc_ip_assigned_at = ?,
             bmc_ip_assigned_by = ?, bmc_ip = ?,
             bmc_ip_verified_at = CASE
               WHEN COALESCE(agent_bmc_ip,'') = ? THEN ?
               ELSE '' END,
             updated_at = ?
           WHERE asset_id = ?",
          list(nb, now, actor, nb, nb, now, now, asset_id))
      }
      hn <- cops_registry_str(a$canonical_hostname) %||%
        cops_registry_str(a$os_hostname) %||%
        cops_registry_str(a$inventory_name)
      if (exists(".cops_asset_history_row", mode = "function"))
        tryCatch(.cops_asset_history_row(con, asset_id, "bmc_assigned",
          list(hostname = hn, rack = cops_registry_str(a$rack),
               ru = cops_registry_str(a$ru),
               height = cops_registry_str(a$height),
               profile = cops_registry_str(a$profile),
               bmc_ip = if (nzchar(new_val)) new_val else NULL,
               lifecycle_state =
                 cops_registry_str(a$lifecycle_state)),
          actor, "", now), error = function(e) NULL)
      tryCatch(cops_identity_history_write(
        asset_id, "bmc_ip", old, new_val, actor,
        if (nzchar(cops_or_dash(reason, ""))) reason else
          "operator assignment", con = con),
        error = function(e) NULL)
    })
    TRUE
  }, error = function(e) e)
  if (inherits(txn, "error"))
    return(fail("write_failed",
                paste("assignment failed:", conditionMessage(txn))))
  tryCatch(cops_audit_log(
           if (nzchar(new_val)) "asset_bmc_assign" else
             "asset_bmc_unassign",
           actor = actor, target = asset_id, result = "ok",
           reason = paste(c(if (nzchar(new_val))
             sprintf("bmc_ip=%s", new_val) else "bmc_ip=",
             sprintf("previous=%s", old),
             cops_or_dash(reason, "")), collapse = "; "),
           email = FALSE), error = function(e) NULL)
  # The projected bmc_ip is assigned-first — refresh so read models and
  # the Active Inventory table see the new value immediately.
  tryCatch(cops_inventory_rows_refresh(con = con, force = TRUE),
           error = function(e) NULL)
  ag <- cops_bmc_ip_normalize(cops_or_dash(a$agent_bmc_ip, ""))
  list(ok = TRUE, asset_id = asset_id, bmc_ip = new_val, previous = old,
       verified = !unassign && !is.na(ag) &&
         identical(ag, cops_bmc_ip_normalize(new_val)),
       error = "", code = "assigned", conflicts = NULL)
}

#' Resolve the racks.csv path an outbox event drains to — an explicit
#' path wins, then the configured constant, then the site config.
cops_csv_sync_path <- function(path = NULL) {
  p <- cops_registry_str(path)
  if (!is.na(p) && nzchar(p)) return(p)
  if (exists("COPS_RACKS_PATH") &&
      nzchar(cops_or_dash(COPS_RACKS_PATH, "")))
    return(COPS_RACKS_PATH)
  cops_registry_str(tryCatch(cops_site()$racks_file,
                             error = function(e) NA_character_))
}

#' Insert one pending racks.csv-sync event INSIDE the caller's
#' transaction — the durable outbox row for a committed placement
#' change.  `event_key` (sha256 of path|op|actor|timestamp) carries a
#' UNIQUE index so an identical same-millisecond enqueue dedupes; that
#' is safe because processing is per-path convergent — one drain
#' exports current truth and satisfies every queued event for the path.
#' Returns invisible(TRUE) — a missing pre-v16 table must never abort
#' the placement write it rides on.
.cops_csv_sync_event_tx <- function(con, path, actor = "",
                                    op = "placement") {
  if (is.null(path) || is.na(path) || !nzchar(path))
    return(invisible(FALSE))
  now <- cops_registry_now()
  key <- substr(cops_registry_sha256(
    paste(path, op, actor, now, sep = "\u001f")), 1L, 32L)
  ok <- tryCatch({
    cops_registry_exec(con,
      "INSERT OR IGNORE INTO csv_sync_events
         (event_key, path, status, attempts, actor, op, created_at,
          updated_at)
       VALUES (?, ?, 'pending', 0, ?, ?, ?, ?)",
      list(key, path, actor, op, now, now))
    TRUE
  }, error = function(e) {
    cops_swallow_log(sprintf("csv_sync_events insert (%s, %s)", op, path), e)
    FALSE
  })
  # FALSE reports the durable outbox row was NOT queued — the caller can
  # fall back to its dirty stamp instead of trusting a converged export.
  invisible(isTRUE(ok))
}

#' v16 backfill: the pre-v16 operator-owned bmc_ip becomes the canonical
#' assignment (audit-marked `v15-backfill`); rows whose agent already
#' reports the same address are stamped verified.  One pending outbox
#' event is queued when placements exist so the next drain rewrites a
#  pre-v16 5-column file to the 4-column contract.  Idempotent.
cops_registry_migrate_v16 <- function(con) {
  now <- cops_registry_now()
  cops_registry_exec(con,
    "UPDATE assets SET bmc_ip_assigned = bmc_ip,
        bmc_ip_assigned_at = COALESCE(updated_at, created_at, ?),
        bmc_ip_assigned_by = 'v15-backfill'
      WHERE COALESCE(bmc_ip,'') != ''
        AND COALESCE(bmc_ip_assigned,'') = ''",
    list(now))
  cops_registry_exec(con,
    "UPDATE assets SET bmc_ip_verified_at =
        COALESCE(bmc_ip_detected_at, last_seen, updated_at, ?)
      WHERE COALESCE(bmc_ip_assigned,'') != ''
        AND COALESCE(bmc_ip_verified_at,'') = ''
        AND bmc_ip_assigned = agent_bmc_ip",
    list(now))
  n <- tryCatch(as.integer(cops_registry_query(con,
    "SELECT COUNT(*) n FROM rack_placements")$n[1]),
    error = function(e) 0L)
  if (isTRUE(n > 0L))
    .cops_csv_sync_event_tx(con, cops_csv_sync_path(NULL),
                            "v16-migration", "contract-upgrade")
  invisible(TRUE)
}

#' v17 data migration — retire vm-guest/hypervisor/generic as stored
#' effective profiles.  Precedence: a valid detected_profile wins
#' (profile_source = auto_detection); without one the asset resolves to
#' "auto" (unresolved).  A locked pin on a retired value is released —
#' the override was never a valid operational profile.  desired_profile
#' queued to a retired token is dropped.  History, virt_json and
#' placements are never touched; each recompute is audit-trailed.
cops_registry_migrate_v17 <- function(con) {
  now <- cops_registry_now()
  retired <- if (exists("COPS_PROFILE_RETIRED")) COPS_PROFILE_RETIRED
    else c("vm-guest", "hypervisor", "generic")
  keys <- if (exists("COPS_PROFILE_KEYS")) COPS_PROFILE_KEYS else
    c("gpu", "cpu", "smp", "cluster-head", "cluster-login", "management",
      "controller", "dtn", "storage", "network", "pdu", "rack_pdu",
      "ups", "oob", "environmental", "cooling")
  in_clause <- paste(rep("?", length(retired)), collapse = ",")
  rows <- cops_registry_query(con, sprintf(
    "SELECT asset_id, profile, detected_profile, profile_mode,
            profile_source, desired_profile, canonical_hostname
       FROM assets WHERE lower(COALESCE(profile,'')) IN (%s)
          OR lower(COALESCE(detected_profile,'')) IN (%s)
          OR lower(COALESCE(desired_profile,'')) IN (%s)",
    in_clause, in_clause, in_clause),
    as.list(c(retired, retired, retired)))
  for (i in seq_len(nrow(rows))) {
    r <- rows[i, ]
    det <- tolower(cops_registry_str(r$detected_profile))
    new_eff <- if (!is.na(det) && det %in% keys) det else "auto"
    cur_mode <- tolower(cops_registry_str(r$profile_mode))
    locked_on_retired <- identical(cur_mode, "locked") &&
      tolower(cops_registry_str(r$profile)) %in% retired
    upd <- list(asset_id = r$asset_id)
    if (tolower(cops_registry_str(r$profile)) %in% retired ||
        locked_on_retired) {
      upd$profile <- new_eff
      upd$profile_mode <- if (locked_on_retired) "auto" else NULL
      upd$profile_source <- "auto_detection"
    }
    if (!is.na(det) && det %in% retired) upd$detected_profile <- "auto"
    des <- tolower(cops_registry_str(r$desired_profile))
    if (!is.na(des) && des %in% retired) upd$desired_profile <- ""
    if (length(upd) > 1L) {
      cops_registry_upsert_asset(upd, con = con)
      if (exists(".cops_asset_history_row", mode = "function"))
        tryCatch(.cops_asset_history_row(con, r$asset_id,
          "profile_migrated",
          list(hostname = cops_registry_str(r$canonical_hostname),
               old_profile = cops_registry_str(r$profile),
               new_profile = cops_registry_str(upd$profile),
               detected = cops_registry_str(r$detected_profile)),
          "v17-migration", "profile/virt separation", now),
          error = function(e) NULL)
    }
  }
  invisible(TRUE)
}

# Inner transaction body — callers holding a transaction (funnel,
# migration) use this directly.  `queue_event = TRUE` (the default for
# direct callers) records the racks.csv outbox event when the state
# change actually removed a placement; loop callers that enqueue one
# event per transaction pass queue_event = FALSE.
.cops_lifecycle_set_tx <- function(con, asset_id, state, actor, reason,
                                   now, a = NULL, queue_event = TRUE) {
  if (is.null(a)) a <- cops_registry_get_asset(asset_id, con)
  old <- tolower(cops_or_dash(a$lifecycle_state, ""))
  if (identical(state, "decommissioned")) {
    n_rm <- cops_registry_exec(con,
      "DELETE FROM rack_placements WHERE asset_id = ?", list(asset_id))
    if (isTRUE(queue_event) && isTRUE(n_rm > 0L))
      .cops_csv_sync_event_tx(con, cops_csv_sync_path(NULL), actor,
                              "decommission")
    tryCatch(cops_registry_exec(con,
      "UPDATE assets SET rack = '', ru = '', height = '' WHERE asset_id = ?",
      list(asset_id)), error = function(e) NULL)
  }
  # Cache mirrors only — placement truth stays rack_placements.  The
  # in_inventory/inventory_present flags mean "the asset has an operator
  # inventory row" — true exactly while commissioned (the export lists
  # commissioned placements only).  The rack/ru/height mirror always
  # re-derives from the placements table so a funnel-side DELETE can
  # never leave a stale mirror behind.
  has_pl <- nrow(tryCatch(cops_registry_query(con,
    "SELECT 1 FROM rack_placements WHERE asset_id = ?",
    list(asset_id)), error = function(e) NULL)[1, , drop = FALSE]) > 0L
  cops_registry_exec(con,
    "UPDATE assets SET lifecycle_state = ?, updated_at = ?,
       in_inventory = ?, inventory_present = ?,
       rack = CASE WHEN ? THEN rack ELSE '' END,
       ru   = CASE WHEN ? THEN ru   ELSE '' END,
       height = CASE WHEN ? THEN height ELSE '' END
     WHERE asset_id = ?",
    list(state, now, if (identical(state, "commissioned")) 1L else 0L,
         if (identical(state, "commissioned")) 1L else 0L,
         has_pl, has_pl, has_pl, asset_id))
  if (exists("cops_asset_history_write", mode = "function") ||
      exists(".cops_asset_history_row", mode = "function")) {
    st <- list(
      hostname = cops_registry_str(a$canonical_hostname) %||%
        cops_registry_str(a$os_hostname) %||% cops_registry_str(a$inventory_name),
      profile = cops_registry_str(a$profile),
      bmc_ip = cops_registry_str(a$agent_bmc_ip) %||% cops_registry_str(a$bmc_ip),
      lifecycle_state = state)
    pl <- cops_registry_query(con,
      "SELECT rack, ru, height FROM rack_placements WHERE asset_id = ?",
      list(asset_id))
    if (nrow(pl)) {
      st$rack <- cops_registry_str(pl$rack[1])
      st$ru <- cops_registry_str(pl$ru[1])
      st$height <- cops_registry_str(pl$height[1])
    }
    if (exists(".cops_asset_history_row", mode = "function")) {
      tryCatch(.cops_asset_history_row(con, asset_id,
        sprintf("lifecycle_%s", state), st, actor, "", now),
        error = function(e) NULL)
    }
  }
  tryCatch(cops_identity_history_write(asset_id, "lifecycle_state",
           old, state, actor, reason, con = con), error = function(e) NULL)
  invisible(TRUE)
}

# --- rack_placements --------------------------------------------------------

#' RU-overlap check inside the caller's transaction: returns the asset_ids
#' whose placements in `rack` overlap the span [ru-height+1, ru].
cops_placement_conflicts <- function(con, rack, ru, height,
                                     exclude_asset_id = NULL) {
  rack <- cops_or_dash(rack, "")
  ru <- suppressWarnings(as.integer(ru))
  height <- suppressWarnings(as.integer(height))
  if (!nzchar(rack) || is.na(ru) || is.na(height) || height < 1L ||
      ru < 1L) return(character(0))
  lo <- ru - height + 1L
  rows <- cops_registry_query(con,
    "SELECT asset_id, ru, height FROM rack_placements WHERE rack = ?",
    list(rack))
  if (!nrow(rows)) return(character(0))
  hit <- rows$asset_id[
    !is.na(rows$ru) & !is.na(rows$height) &
      (as.integer(rows$ru) >= lo) &
      (as.integer(rows$ru) - as.integer(rows$height) + 1L) <= ru]
  if (!is.null(exclude_asset_id))
    hit <- hit[hit != exclude_asset_id]
  unique(hit)
}

#' Display labels for placement-conflict asset_ids — the conflict API
#' keys on asset_id but operators see hostname; fall back to the id.
cops_placement_conflict_labels <- function(con, ids) {
  ids <- unique(c(ids %||% character(0)))
  if (!length(ids)) return(character(0))
  df <- tryCatch(cops_registry_query(con, sprintf(paste0(
      "SELECT asset_id, COALESCE(NULLIF(inventory_name,''), ",
      "NULLIF(canonical_hostname,''), NULLIF(os_hostname,''), ",
      "asset_id) AS nm FROM assets WHERE asset_id IN (%s)"),
      paste(rep("?", length(ids)), collapse = ",")),
      as.list(ids)), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(ids)
  lbl <- stats::setNames(as.character(df$nm), as.character(df$asset_id))
  vapply(ids, function(i) cops_or_dash(lbl[[i]], i), character(1))
}

#' Upsert/delete one asset's placement inside the caller's transaction.
#' `queue_event` (default TRUE for direct callers) records the durable
#' racks.csv outbox event when the row actually changed; transaction
#' loops that enqueue one event themselves pass queue_event = FALSE.
#' Returns list(ok, conflict = <asset_ids>).
.cops_placement_set_tx <- function(con, asset_id, rack, ru, height,
                                   actor, source, now,
                                   queue_event = TRUE) {
  rack <- trimws(cops_or_dash(rack, ""))
  ru <- suppressWarnings(as.integer(cops_or_dash(ru, "")))
  height <- suppressWarnings(as.integer(cops_or_dash(height, "")))
  if (is.na(height) || height < 1L) height <- 1L
  if (!nzchar(rack) || is.na(ru)) {
    n_rm <- cops_registry_exec(con,
      "DELETE FROM rack_placements WHERE asset_id = ?", list(asset_id))
    if (isTRUE(queue_event) && isTRUE(n_rm > 0L))
      .cops_csv_sync_event_tx(con, cops_csv_sync_path(NULL), actor,
                              source)
    tryCatch(cops_registry_exec(con,
      "UPDATE assets SET rack = '', ru = '', height = '' WHERE asset_id = ?",
      list(asset_id)), error = function(e) NULL)
    return(list(ok = TRUE, conflict = character(0), placed = FALSE))
  }
  conflict <- cops_placement_conflicts(con, rack, ru, height, asset_id)
  if (length(conflict)) return(list(ok = FALSE, conflict = conflict))
  existing <- cops_registry_query(con,
    "SELECT asset_id, rack, ru, height, placed_at, placed_by
     FROM rack_placements WHERE asset_id = ?", list(asset_id))
  # Only a real placement delta dirties the export — an idempotent upsert
  # (same rack/ru/height re-asserted, e.g. a profile-only edit through the
  # funnel) must not queue a csv_sync_events row.
  changed <- !nrow(existing) ||
    !identical(cops_or_dash(existing$rack[1], ""), rack) ||
    !identical(suppressWarnings(as.integer(existing$ru[1])), ru) ||
    !identical(suppressWarnings(as.integer(existing$height[1])), height)
  if (nrow(existing)) {
    cops_registry_exec(con,
      "UPDATE rack_placements SET rack = ?, ru = ?, height = ?,
         updated_at = ?, source = ? WHERE asset_id = ?",
      list(rack, ru, height, now, source, asset_id))
  } else {
    cops_registry_exec(con,
      "INSERT INTO rack_placements
         (asset_id, rack, ru, height, placed_by, placed_at, updated_at,
          source)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
      list(asset_id, rack, ru, height, actor, now, now, source))
  }
  if (isTRUE(queue_event) && isTRUE(changed))
    .cops_csv_sync_event_tx(con, cops_csv_sync_path(NULL), actor, source)
  tryCatch(cops_registry_exec(con,
    "UPDATE assets SET rack = ?, ru = ?, height = ? WHERE asset_id = ?",
    list(rack, as.character(ru), as.character(height), asset_id)),
    error = function(e) NULL)
  list(ok = TRUE, conflict = character(0), placed = TRUE,
       changed = isTRUE(changed))
}

#' The canonical inventory frame — built from the registry, not the CSV.
#' One row per non-decommissioned asset (placed and unplaced alike) plus
#' synthesized blank-hostname rows for registered empty racks.  Columns
#' match the legacy canonical frame: hostname, rack, ru, height, profile,
#' bmc_ip, bmc_user, bmc_check, cluster, agent_asset_id (+ asset_kind).
cops_inventory_frame_db <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  rows <- cops_registry_query(con, paste0(
    "SELECT a.asset_id,",
    " COALESCE(NULLIF(a.inventory_name,''),",
    "          NULLIF(a.canonical_hostname,''),",
    "          NULLIF(a.os_hostname,''), '') AS hostname,",
    " COALESCE(p.rack,'') AS rack,",
    " COALESCE(CAST(p.ru AS TEXT),'') AS ru,",
    " COALESCE(CAST(p.height AS TEXT),'') AS height,",
    " COALESCE(a.profile,'') AS profile,",
    # Effective BMC: the operator's canonical assignment wins, then the
    # agent-reported value, then the legacy mirror.  agent_bmc_ip is
    # carried as a separate frame column (not a FILE column) so live-key
    # diagnostics still match on the AGENT's claim, never the assignment.
    " COALESCE(NULLIF(a.bmc_ip_assigned,''),",
    "          NULLIF(a.agent_bmc_ip,''),",
    "          NULLIF(a.bmc_ip,''), '') AS bmc_ip,",
    " COALESCE(a.agent_bmc_ip,'') AS agent_bmc_ip,",
    " COALESCE(a.bmc_ip_assigned,'') AS bmc_ip_assigned,",
    " COALESCE(a.bmc_ip_assigned_by,'') AS bmc_ip_assigned_by,",
    " COALESCE(a.bmc_ip_verified_at,'') AS bmc_ip_verified_at,",
    " COALESCE(a.bmc_user,'') AS bmc_user,",
    " COALESCE(a.bmc_check,'') AS bmc_check,",
    " COALESCE(a.cluster,'') AS cluster,",
    " COALESCE(a.asset_kind,'server') AS asset_kind,",
    " COALESCE(a.lifecycle_state,'') AS lifecycle_state",
    " FROM assets a LEFT JOIN rack_placements p ON p.asset_id = a.asset_id",
    " WHERE COALESCE(a.lifecycle_state,'') NOT IN",
    "   ('decommissioned','retired','merged')"))
  # Rack placeholders: every registered rack surfaces as a blank-hostname
  # row (same shape as the CSV-era placeholder) so rack-add/remove and the
  # rack-name picker keep working when a rack holds no devices.
  racks <- tryCatch(cops_registry_query(con,
    "SELECT rack, height FROM racks"), error = function(e) NULL)
  ph <- NULL
  if (!is.null(racks) && nrow(racks)) {
    ph <- data.frame(
      asset_id = rep("", nrow(racks)),
      hostname = rep("", nrow(racks)),
      rack = as.character(racks$rack),
      ru = as.character(racks$height),
      height = as.character(racks$height),
      profile = "", bmc_ip = "", agent_bmc_ip = "",
      bmc_ip_assigned = "", bmc_ip_assigned_by = "",
      bmc_ip_verified_at = "",
      bmc_user = "", bmc_check = "",
      cluster = "", asset_kind = "rack", lifecycle_state = "",
      stringsAsFactors = FALSE)
  }
  cols <- c("hostname", "rack", "ru", "height", "profile", "bmc_ip",
            "agent_bmc_ip", "bmc_ip_assigned", "bmc_ip_assigned_by",
            "bmc_ip_verified_at",
            "bmc_user", "bmc_check", "cluster",
            "asset_id", "asset_kind", "lifecycle_state")
  for (nm in cols) if (!nm %in% names(rows)) rows[[nm]] <- ""
  frame <- rbind(rows[, cols], if (!is.null(ph)) ph[, cols])
  frame[is.na(frame)] <- ""
  names(frame)[names(frame) == "asset_id"] <- "agent_asset_id"
  frame
}

#' Rebuild inventory_rows from the registry frame inside ONE transaction —
#' DELETE+INSERT under a single commit so SQLite readers (WAL snapshot
#' isolation) always see the old or the new projection, never an empty
#' table mid-refresh.  `source_revision` is the sha of the serialized DB
#' frame.  `path` is accepted for call compatibility and ignored.
cops_inventory_rows_refresh <- function(path = NULL, con = NULL,
                                        force = FALSE) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  frame <- cops_inventory_frame_db(con)
  # Content-equivalence: identical frames carry an identical revision and
  # skip the rewrite entirely (same contract as the CSV-era revision gate).
  ftxt <- paste(vapply(names(frame), function(nm)
    paste(as.character(frame[[nm]]), collapse = "\u001f"),
    character(1)), collapse = "\u001e")
  rev <- cops_registry_sha256(ftxt)
  cur <- tryCatch(DBI::dbGetQuery(con,
    "SELECT COALESCE(MAX(source_revision),'') r FROM inventory_rows")$r[1],
    error = function(e) "")
  if (!force && nzchar(rev) && identical(rev, cur) &&
      nrow(frame) == tryCatch(as.integer(DBI::dbGetQuery(con,
        "SELECT COUNT(*) n FROM inventory_rows")$n[1]),
        error = function(e) -1L)) {
    return(invisible(rev))
  }
  if (!is.null(frame) && nrow(frame) &&
      "bmc_ip" %in% names(frame)) {
    nb <- vapply(frame$bmc_ip, function(x) {
      n <- cops_bmc_ip_normalize(x); if (is.na(n)) "" else n
    }, character(1))
    drop <- nzchar(nb) & duplicated(nb)
    if (any(drop)) {
      tryCatch(cops_audit_log("inventory_rows_bmc_dedupe",
               target = paste(unique(nb[drop]), collapse = ","),
               result = "warn", actor = "registry", email = FALSE),
               error = function(e) NULL)
      frame <- frame[!drop, , drop = FALSE]
    }
  }
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, "DELETE FROM inventory_rows")
    if (nrow(frame)) {
      now <- cops_registry_now()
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

# --- v15 data migration -----------------------------------------------------

#' Plan the v15 migration against the current inventory_rows projection.
#' Pure read — used by the registry init step and the migrate tool's
#' dry-run.  Returns a per-row plan plus summary counts.
cops_registry_v15_plan <- function(con) {
  inv <- tryCatch(cops_registry_query(con,
    "SELECT row_id, asset_id, hostname, bmc_ip, bmc_user, bmc_check,
            rack, ru, height, profile, cluster
       FROM inventory_rows"), error = function(e) NULL)
  assets <- cops_registry_query(con,
    "SELECT asset_id, canonical_hostname, os_hostname, inventory_name,
            agent_bmc_ip, bmc_ip, profile, bmc_user, bmc_check,
            lifecycle_state, agent_id, asset_kind
       FROM assets")
  rows <- list()
  counts <- list(placed = 0L, infra_created = 0L, unmatched = 0L,
                 conflicts = 0L, placeholders = 0L, blank = 0L,
                 pdu_bay = 0L)
  if (!is.null(inv) && nrow(inv)) {
    for (i in seq_len(nrow(inv))) {
      r <- as.list(inv[i, , drop = FALSE])
      hn <- trimws(cops_or_dash(r$hostname, ""))
      rack <- trimws(cops_or_dash(r$rack, ""))
      ru <- trimws(cops_or_dash(r$ru, ""))
      entry <- list(row = r, action = "none", bind_asset = NULL)
      if (!nzchar(hn) && nzchar(rack)) {
        entry$action <- "rack_placeholder"
        counts$placeholders <- counts$placeholders + 1L
      } else if (!nzchar(rack) || !nzchar(ru)) {
        # Unplaced rows bind or become discovered infra assets — they are
        # never silently dropped.
        entry$bind_asset <- .cops_v15_bind(r, assets)
        if (is.null(entry$bind_asset$asset_id) &&
            !isTRUE(entry$bind_asset$ambiguous)) {
          entry$action <- "infra_create_unplaced"
          counts$infra_created <- counts$infra_created + 1L
        } else if (isTRUE(entry$bind_asset$ambiguous)) {
          entry$action <- "unmatched_ambiguous"
          counts$unmatched <- counts$unmatched + 1L
        } else {
          entry$action <- "unplaced"
        }
        counts$blank <- counts$blank + 1L
      } else {
        entry$bind_asset <- .cops_v15_bind(r, assets)
        # Vertical-PDU bay rows (ru "1.1"-"1.4") are zero-U placements the
        # integer-RU model cannot express — rack_pdus.csv owns bay
        # bindings.  Bind the asset, report the row, place nothing.
        if (grepl("^1\\.[1-4]$", ru)) {
          entry$action <- "pdu_bay"
          counts$pdu_bay <- counts$pdu_bay + 1L
        } else if (is.null(entry$bind_asset$asset_id)) {
          if (isTRUE(entry$bind_asset$ambiguous)) {
            entry$action <- "unmatched_ambiguous"
            counts$unmatched <- counts$unmatched + 1L
          } else {
            entry$action <- "infra_create"
            counts$infra_created <- counts$infra_created + 1L
          }
        } else {
          entry$action <- "place"
          counts$placed <- counts$placed + 1L
        }
      }
      rows[[length(rows) + 1L]] <- entry
    }
  }
  list(rows = rows, counts = counts, assets = assets)
}

#' Bind one projected inventory row to an asset: projected asset_id first,
#' then normalized bmc_ip == agent_bmc_ip, then a unique case-insensitive
#' hostname match across canonical/os/inventory names.  Hostname binding
#' deliberately beats infra-asset creation — a row named like an existing
#' asset is that asset's placement.
.cops_v15_bind <- function(r, assets) {
  aid <- cops_registry_str(r$asset_id)
  if (!is.na(aid) && nzchar(aid) &&
      aid %in% assets$asset_id) {
    return(list(asset_id = aid, bound_by = "asset_id"))
  }
  nb <- cops_bmc_ip_normalize(cops_or_dash(r$bmc_ip, ""))
  if (!is.na(nb)) {
    hit <- which(vapply(assets$agent_bmc_ip, function(x) {
      n <- cops_bmc_ip_normalize(x); !is.na(n) && n == nb
    }, logical(1)))
    if (length(hit) == 1L)
      return(list(asset_id = assets$asset_id[hit], bound_by = "bmc_ip"))
    if (length(hit) > 1L)
      return(list(asset_id = NULL, ambiguous = TRUE, bound_by = "bmc_ip"))
  }
  hn <- tolower(trimws(cops_or_dash(r$hostname, "")))
  if (nzchar(hn)) {
    match_name <- function(v) {
      lv <- tolower(trimws(as.character(v)))
      lv[is.na(lv)] <- ""
      nzchar(lv) & lv == hn
    }
    hit <- which(match_name(assets$canonical_hostname) |
                 match_name(assets$os_hostname) |
                 match_name(assets$inventory_name))
    if (length(hit) == 1L)
      return(list(asset_id = assets$asset_id[hit], bound_by = "hostname"))
    if (length(hit) > 1L)
      return(list(asset_id = NULL, ambiguous = TRUE, bound_by = "hostname"))
  }
  list(asset_id = NULL, ambiguous = FALSE)
}

#' Apply the v15 plan inside ONE transaction and rebuild inventory_rows.
#' Called from cops_registry_init() when user_version < 15 — re-running on
#' a v15-stamped database is a no-op (init fast-paths out before this).
cops_registry_migrate_v15 <- function(con) {
  plan <- cops_registry_v15_plan(con)
  counts <- plan$counts
  now <- cops_registry_now()
  report <- c(list(schema = 15L, at = now), counts,
              list(details = list()))
  DBI::dbWithTransaction(con, {
    for (entry in plan$rows) {
      r <- entry$row
      hn <- trimws(cops_or_dash(r$hostname, ""))
      rack <- trimws(cops_or_dash(r$rack, ""))
      ru <- suppressWarnings(as.integer(trimws(cops_or_dash(r$ru, ""))))
      height <- suppressWarnings(as.integer(trimws(
        cops_or_dash(r$height, ""))))
      if (is.na(height) || height < 1L) height <- 1L

      if (identical(entry$action, "rack_placeholder")) {
        cops_registry_exec(con,
          "INSERT OR IGNORE INTO racks (rack, height, created_at,
             updated_at) VALUES (?, ?, ?, ?)",
          list(rack, if (is.na(ru)) height else ru, now, now))
        next
      }
      if (identical(entry$action, "unplaced")) {
        # Bound unplaced row -> lifecycle discovered, no placement.
        .cops_lifecycle_set_tx(con, entry$bind_asset$asset_id,
                               "discovered", "v15-migration",
                               "v15 placement migration", now,
                               queue_event = FALSE)
        next
      }
      if (identical(entry$action, "pdu_bay") &&
          !is.null(entry$bind_asset$asset_id)) {
        # Bound vertical-PDU bay row: the bay claim lives in
        # rack_pdus.csv; the asset stays discovered, no placement.
        .cops_lifecycle_set_tx(con, entry$bind_asset$asset_id,
                               "discovered", "v15-migration",
                               "v15 placement migration", now,
                               queue_event = FALSE)
        report$details[[length(report$details) + 1L]] <- list(
          hostname = hn, action = "pdu_bay",
          reason = sprintf(
            "vertical-PDU bay '%s' — bay binding lives in rack_pdus.csv",
            cops_or_dash(r$ru, "")))
        next
      }
      # An UNBOUND bay row falls through to the infra-create path below
      # (discovered, never silently dropped).

      aid <- entry$bind_asset$asset_id
      if (is.null(aid)) {
        if (isTRUE(entry$bind_asset$ambiguous)) {
          report$details[[length(report$details) + 1L]] <- list(
            hostname = hn, action = "skipped",
            reason = "ambiguous hostname — multiple assets match")
          next
        }
        # Unbound row -> agent-less infra asset, seeded by hostname so a
        # re-run produces the same ids.  Placed rows commission; blank-
        # rack rows stay discovered (present, just not placed).
        aid <- cops_asset_new_id(seed = paste0("infra:", tolower(hn)))
        if (aid %in% plan$assets$asset_id ||
            nrow(cops_registry_query(con,
              "SELECT 1 FROM assets WHERE asset_id = ?", list(aid)))) {
          aid <- cops_asset_new_id()
        }
        new_lifecycle <- if (entry$action %in%
            c("infra_create_unplaced", "pdu_bay"))
          "discovered" else "commissioned"
        nb <- cops_bmc_ip_normalize(cops_or_dash(r$bmc_ip, ""))
        cops_registry_upsert_asset(list(
          asset_id = aid,
          inventory_name = hn,
          canonical_hostname = hn,
          profile = if (exists("cops_profile_normalize",
                               mode = "function"))
            cops_profile_normalize(cops_or_dash(r$profile, "auto"))
            else cops_or_dash(r$profile, "auto"),
          bmc_ip = if (is.na(nb)) cops_or_dash(r$bmc_ip, "") else nb,
          bmc_user = cops_or_dash(r$bmc_user, ""),
          bmc_check = cops_or_dash(r$bmc_check, ""),
          cluster = cops_or_dash(r$cluster, ""),
          asset_kind = "infra",
          lifecycle_state = new_lifecycle,
          status = "inventory_only"), con = con)
        if (exists(".cops_asset_history_row", mode = "function"))
          tryCatch(.cops_asset_history_row(con, aid, "migrated",
            list(hostname = hn, rack = rack, ru = r$ru, height = r$height,
                 profile = cops_or_dash(r$profile, ""),
                 bmc_ip = cops_or_dash(r$bmc_ip, ""),
                 lifecycle_state = new_lifecycle),
            "v15-migration", "", now), error = function(e) NULL)
        plan$assets <- rbind(plan$assets, data.frame(
          asset_id = aid, canonical_hostname = hn, os_hostname = "",
          inventory_name = hn, agent_bmc_ip = "", bmc_ip = "",
          profile = "", bmc_user = "", bmc_check = "",
          lifecycle_state = new_lifecycle, agent_id = "",
          asset_kind = "infra", stringsAsFactors = FALSE))
        if (entry$action %in% c("infra_create_unplaced", "pdu_bay")) next
      }

      # Placement (bound asset or freshly-created infra).
      if (is.na(ru)) {
        report$details[[length(report$details) + 1L]] <- list(
          hostname = hn, action = "skipped",
          reason = sprintf("non-integer ru '%s' (bay-shaped placement)",
                           cops_or_dash(r$ru, "")))
        counts$conflicts <- counts$conflicts + 1L
        next
      }
      conflict <- cops_placement_conflicts(con, rack, ru, height, aid)
      if (length(conflict)) {
        report$details[[length(report$details) + 1L]] <- list(
          hostname = hn, action = "skipped",
          reason = sprintf("RU span overlaps %s at %s U%d",
                           paste(cops_placement_conflict_labels(con, conflict),
                                 collapse = ","), rack, ru))
        counts$conflicts <- counts$conflicts + 1L
        next
      }
      .cops_placement_set_tx(con, aid, rack, ru, height,
                             "v15-migration", "v15-migration", now,
                             queue_event = FALSE)
      .cops_lifecycle_set_tx(con, aid, "commissioned",
                             "v15-migration", "v15 placement migration",
                             now, queue_event = FALSE)

      # Field copy: fill only blanks — never overwrite a live agent's
      # facts (agent-owned profile stays when the asset has an agent).
      a <- cops_registry_get_asset(aid, con)
      upd <- list()
      cur_prof <- cops_or_dash(a$profile, "")
      # Blank, `auto`, or a retired classification all mean "no confident
      # operational profile yet" — the migration may fill them.
      retired <- if (exists("COPS_PROFILE_RETIRED")) COPS_PROFILE_RETIRED
        else c("generic", "vm-guest", "hypervisor")
      if (!nzchar(cur_prof) || cur_prof %in% c("auto", retired)) {
        if (!nzchar(cops_or_dash(a$agent_id, ""))) {
          newp <- if (exists("cops_profile_normalize", mode = "function"))
            cops_profile_normalize(cops_or_dash(r$profile, ""))
            else cops_or_dash(r$profile, "")
          if (nzchar(newp)) upd$profile <- newp
        }
      }
      for (f in c("bmc_user", "bmc_check")) {
        if (!nzchar(cops_or_dash(a[[f]], "")) &&
            nzchar(cops_or_dash(r[[f]], "")))
          upd[[f]] <- cops_or_dash(r[[f]], "")
      }
      # A bound asset with no BMC key inherits the row's bmc_ip (operator
      # identity); agent-reported BMC is never overwritten.
      if (!nzchar(cops_or_dash(a$bmc_ip, "")) &&
          !nzchar(cops_or_dash(a$agent_bmc_ip, ""))) {
        nb <- cops_bmc_ip_normalize(cops_or_dash(r$bmc_ip, ""))
        if (!is.na(nb)) upd$bmc_ip <- nb
      }
      if (!nzchar(cops_or_dash(a$cluster, "")) &&
          nzchar(cops_or_dash(r$cluster, "")))
        upd$cluster <- cops_or_dash(r$cluster, "")
      if (length(upd)) {
        upd$asset_id <- aid
        cops_registry_upsert_asset(upd, con = con)
      }
    }

    # Lifecycle restatement for every asset touched or untouched by rows:
    # active -> discovered (commissioned iff placed); retired ->
    # decommissioned.  lifecycle_state already set above stays.
    cops_registry_exec(con,
      "UPDATE assets SET lifecycle_state = 'decommissioned'
         WHERE COALESCE(lifecycle_state,'') = 'retired'")
    cops_registry_exec(con,
      "UPDATE assets SET lifecycle_state = 'discovered'
         WHERE COALESCE(lifecycle_state,'') IN ('', 'active')
           AND asset_id NOT IN (SELECT asset_id FROM rack_placements)")
    cops_registry_exec(con,
      "UPDATE assets SET lifecycle_state = 'commissioned'
         WHERE COALESCE(lifecycle_state,'') IN ('', 'active', 'discovered')
           AND asset_id IN (SELECT asset_id FROM rack_placements)")
  })

  # Re-project the read model from the DB (DELETE+INSERT, one txn).
  cops_inventory_rows_refresh(con = con, force = TRUE)

  # Counts the caller reports.
  report$counts <- counts
  report
}

#' Persist the v15 migration report beside the registry.
cops_registry_v15_report <- function(report) {
  dir <- file.path(dirname(cops_registry_path()), "migrations")
  dir.create(dir, recursive = TRUE, showWarnings = FALSE, mode = "0750")
  path <- file.path(dir, sprintf("v15-placements-%s.json",
    format(Sys.time(), "%Y%m%dT%H%M%SZ", tz = "UTC")))
  c <- report$counts %||% report[c("placed", "infra_created", "unmatched",
                                   "conflicts", "placeholders", "blank",
                                   "pdu_bay")]
  out <- list(schema = 15L, at = report$at %||% cops_registry_now(),
              placed = c$placed %||% 0L,
              infra_created = c$infra_created %||% 0L,
              unmatched = c$unmatched %||% 0L,
              conflicts = c$conflicts %||% 0L,
              placeholders = c$placeholders %||% 0L,
              blank = c$blank %||% 0L,
              pdu_bay = c$pdu_bay %||% 0L,
              details = report$details %||% list())
  writeLines(jsonlite::toJSON(out, pretty = TRUE, auto_unbox = TRUE),
             path, useBytes = TRUE)
  path
}
