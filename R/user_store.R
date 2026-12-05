# =============================================================================
# user_store.R — Canonical user registry, reputation ledger, incidents,
# warning-template catalog, and per-user notice log (SQLite).
#
# Owns the authoritative credit balance.  The notification outbox stays the
# transport of record; user_notice_log links each queued warning to its
# user/incident/credit-transaction snapshot for audit.
# =============================================================================

cops_users_db <- function() {
  path <- tryCatch(cops_site()$users_db, error = function(e) "")
  if (is.null(path) || !nzchar(as.character(path)[1])) {
    path <- file.path(tempdir(), "cops-users.sqlite")
  }
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  con <- DBI::dbConnect(RSQLite::SQLite(), path)
  try(DBI::dbExecute(con, "PRAGMA busy_timeout = 5000"), silent = TRUE)
  try(DBI::dbExecute(con, "PRAGMA foreign_keys = ON"), silent = TRUE)
  con
}

cops_users_init <- function() {
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  stmts <- c(
    "CREATE TABLE IF NOT EXISTS users (
      canonical_user_id TEXT PRIMARY KEY,
      network_id TEXT NOT NULL UNIQUE,
      display_name TEXT,
      email TEXT,
      email_verified INTEGER NOT NULL DEFAULT 0,
      email_source TEXT,
      title TEXT,
      department TEXT,
      uid INTEGER,
      gid INTEGER,
      primary_group TEXT,
      groups_json TEXT,
      slurm_json TEXT,
      clusters_json TEXT,
      directory_source TEXT,
      synced_at TEXT,
      sync_status TEXT DEFAULT 'never',
      reputation_credit INTEGER NOT NULL DEFAULT 100,
      confirmed_violations INTEGER NOT NULL DEFAULT 0,
      last_warning_at TEXT,
      created_at TEXT,
      updated_at TEXT)",
    "CREATE TABLE IF NOT EXISTS user_identities (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      canonical_user_id TEXT NOT NULL,
      cluster TEXT,
      node TEXT,
      source TEXT,
      uid INTEGER,
      gid INTEGER,
      groups_json TEXT,
      synced_at TEXT,
      UNIQUE(canonical_user_id, cluster, node))",
    "CREATE TABLE IF NOT EXISTS incidents (
      incident_id TEXT PRIMARY KEY,
      canonical_user_id TEXT NOT NULL,
      finding_id TEXT UNIQUE,
      policy_id TEXT,
      policy_name TEXT,
      policy_type TEXT,
      severity TEXT,
      status TEXT NOT NULL DEFAULT 'pending',
      description TEXT,
      cluster TEXT,
      node TEXT,
      measured_value TEXT,
      threshold TEXT,
      duration TEXT,
      impact_summary TEXT,
      evidence_json TEXT,
      repeat_count INTEGER NOT NULL DEFAULT 0,
      credit_txn_id TEXT,
      confirmed_by TEXT,
      confirmed_at TEXT,
      review_reason TEXT,
      resolved_at TEXT,
      created_at TEXT,
      updated_at TEXT)",
    "CREATE TABLE IF NOT EXISTS credit_ledger (
      txn_id TEXT PRIMARY KEY,
      canonical_user_id TEXT NOT NULL,
      incident_id TEXT,
      kind TEXT NOT NULL,
      points INTEGER NOT NULL,
      credit_before INTEGER NOT NULL,
      credit_after INTEGER NOT NULL,
      actor TEXT,
      reason TEXT,
      ref TEXT,
      dedupe_key TEXT UNIQUE,
      reverses_txn TEXT,
      created_at TEXT)",
    "CREATE INDEX IF NOT EXISTS idx_credit_ledger_user
      ON credit_ledger(canonical_user_id)",
    "CREATE TABLE IF NOT EXISTS reputation_policies (
      version TEXT PRIMARY KEY,
      rules_json TEXT,
      active INTEGER NOT NULL DEFAULT 1,
      created_at TEXT)",
    "CREATE TABLE IF NOT EXISTS warning_templates (
      template_id TEXT PRIMARY KEY,
      name TEXT,
      severity TEXT,
      default_deduction INTEGER NOT NULL DEFAULT 0,
      policy_id TEXT,
      subject TEXT,
      body_text TEXT,
      body_html TEXT,
      manual_enabled INTEGER NOT NULL DEFAULT 1,
      auto_mode TEXT NOT NULL DEFAULT 'manual',
      require_admin_confirm INTEGER NOT NULL DEFAULT 0,
      cooldown_hours INTEGER,
      max_per_day INTEGER,
      version INTEGER NOT NULL DEFAULT 1,
      updated_by TEXT,
      updated_at TEXT)",
    "CREATE TABLE IF NOT EXISTS user_notice_log (
      notice_id TEXT PRIMARY KEY,
      message_id TEXT,
      canonical_user_id TEXT,
      recipient TEXT,
      template_id TEXT,
      template_version INTEGER,
      incident_id TEXT,
      credit_txn_id TEXT,
      notice_severity TEXT,
      credit_before INTEGER,
      credit_after INTEGER,
      origin TEXT,
      actor TEXT,
      trigger_source TEXT,
      note TEXT,
      dedupe_key TEXT UNIQUE,
      resend_of TEXT,
      reason TEXT,
      status TEXT DEFAULT 'queued',
      queued_at TEXT)")
  for (s in stmts) DBI::dbExecute(con, s)
  cops_users_migrate(con)
  invisible(TRUE)
}

cops_users_migrate <- function(con) {
  add_col <- function(table, col, ddl) {
    cols <- tryCatch(
      DBI::dbGetQuery(con, sprintf("PRAGMA table_info(%s)", table))$name,
      error = function(e) character(0))
    if (!(col %in% cols)) DBI::dbExecute(con, ddl)
  }
  add_col("users", "training_json", "ALTER TABLE users ADD COLUMN training_json TEXT")
  add_col("users", "ldap_dn", "ALTER TABLE users ADD COLUMN ldap_dn TEXT")
  add_col("incidents", "policy_name", "ALTER TABLE incidents ADD COLUMN policy_name TEXT")
  add_col("incidents", "impact_class",
          "ALTER TABLE incidents ADD COLUMN impact_class TEXT DEFAULT 'policy_breach_only'")
  add_col("incidents", "appeal_reason",
          "ALTER TABLE incidents ADD COLUMN appeal_reason TEXT")
  add_col("incidents", "appealed_at",
          "ALTER TABLE incidents ADD COLUMN appealed_at TEXT")
  add_col("incidents", "dismissed_reason",
          "ALTER TABLE incidents ADD COLUMN dismissed_reason TEXT")
  add_col("incidents", "closed_at",
          "ALTER TABLE incidents ADD COLUMN closed_at TEXT")
  add_col("credit_ledger", "policy_version",
          "ALTER TABLE credit_ledger ADD COLUMN policy_version TEXT")
  invisible(TRUE)
}

cops_users_now <- function() {
  format(Sys.time(), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
}

# DBI list-params must be length-1 — NULL becomes NA, never dropped.
cops_users_na <- function(x) {
  if (is.null(x) || length(x) == 0) return(NA_character_)
  v <- as.character(x)[1]
  if (is.na(v)) NA_character_ else v
}

cops_users_naint <- function(x) {
  if (is.null(x) || length(x) == 0) return(NA_integer_)
  v <- suppressWarnings(as.integer(x)[1])
  if (is.na(v)) NA_integer_ else v
}

cops_users_txn_id <- function(prefix) {
  paste0(prefix, "-", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
         paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
}

#' Canonical user id: stable across clusters, keyed on the institution
#' realm + lowercase network id so numeric UIDs never drive merging.
cops_canonical_user_id <- function(network_id, realm = NULL) {
  nid <- tolower(trimws(cops_or_dash(network_id, "")))
  if (!nzchar(nid)) return(NULL)
  rlm <- tolower(trimws(cops_or_dash(realm, "")))
  if (!nzchar(rlm)) {
    rlm <- tryCatch(tolower(as.character(cops_site()$fnd)[1]),
                    error = function(e) "")
  }
  if (!nzchar(rlm)) rlm <- "local"
  paste0("usr-", substr(as.character(
    openssl::sha256(paste0(rlm, "|", nid))), 1, 20))
}

cops_user_get <- function(canonical_user_id = NULL, network_id = NULL) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  if (!is.null(canonical_user_id)) {
    row <- DBI::dbGetQuery(con,
      "SELECT * FROM users WHERE canonical_user_id = ?",
      list(as.character(canonical_user_id)))
  } else if (!is.null(network_id)) {
    row <- DBI::dbGetQuery(con,
      "SELECT * FROM users WHERE lower(network_id) = lower(?)",
      list(trimws(as.character(network_id))))
  } else {
    return(NULL)
  }
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}

#' Bulk lookup by network_id — one connection + one IN() query instead of
#' N cops_user_get() round-trips.  Returns a list keyed by lower(network_id).
cops_users_get_by_network_ids <- function(network_ids) {
  ids <- unique(tolower(trimws(cops_or_dash(network_ids, character(0)))))
  ids <- ids[nzchar(ids)]
  if (!length(ids)) return(list())
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  ph <- paste(rep("?", length(ids)), collapse = ",")
  df <- DBI::dbGetQuery(con, sprintf(
    "SELECT * FROM users WHERE lower(network_id) IN (%s)", ph),
    as.list(ids))
  out <- list()
  for (i in seq_len(nrow(df)))
    out[[tolower(as.character(df$network_id[i]))]] <-
      as.list(df[i, , drop = FALSE])
  out
}

cops_user_list <- function(search = NULL, limit = 200) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  if (nzchar(cops_or_dash(search, ""))) {
    DBI::dbGetQuery(con, paste0(
      "SELECT * FROM users WHERE network_id LIKE ? OR display_name LIKE ? ",
      "OR email LIKE ? ORDER BY network_id LIMIT ?"),
      list(paste0("%", search, "%"), paste0("%", search, "%"),
           paste0("%", search, "%"), as.integer(limit)))
  } else {
    DBI::dbGetQuery(con,
      "SELECT * FROM users ORDER BY network_id LIMIT ?",
      list(as.integer(limit)))
  }
}

#' Upsert a canonical user from a normalized identity record.
#' Never merges on uid alone — the network id within the realm is the key.
cops_user_upsert <- function(rec) {
  if (is.null(rec) || !nzchar(cops_or_dash(rec$network_id, ""))) return(NULL)
  # Placeholder/provider-suffixed GECOS ("mxa1026 LDAP", "… LDAP User")
  # is boilerplate — never persist it as a person's name.  Strip at the
  # write chokepoint so producers that bypass the normalizer are covered
  # too; empty residue falls back to the network id at bind time.
  if (exists("cops_user_strip_placeholder_name", mode = "function")) {
    stripped <- cops_user_strip_placeholder_name(rec$display_name)
    rec$display_name <- if (nzchar(stripped)) stripped else NULL
  }
  cops_users_init()
  cuid <- cops_canonical_user_id(rec$network_id, rec$realm)
  now <- cops_users_now()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  existing <- DBI::dbGetQuery(con,
    "SELECT canonical_user_id, email, email_verified, email_source FROM users
     WHERE canonical_user_id = ?", list(cuid))
  if (nrow(existing) == 0) {
    # Rows written under a different realm produce a different canonical
    # id — match the same person by network_id and keep their stored id
    # (incidents, identity links and notice logs reference it) rather
    # than INSERT a duplicate row that violates UNIQUE(network_id).
    alt <- DBI::dbGetQuery(con,
      "SELECT canonical_user_id, email, email_verified, email_source FROM users
       WHERE lower(network_id) = lower(?) LIMIT 1",
      list(trimws(rec$network_id)))
    if (nrow(alt)) {
      existing <- alt
      cuid <- alt$canonical_user_id[1]
    }
  }
  is_new <- nrow(existing) == 0
  # A directory/admin-verified email is never clobbered by a sync that
  # carries no email attribute.
  email <- rec$email
  email_verified <- as.integer(isTRUE(rec$email_verified))
  email_source <- cops_or_dash(rec$email_source, "")
  if (!is_new) {
    if (is.null(email) || !nzchar(cops_or_dash(email, ""))) {
      email <- existing$email[1]
      email_verified <- existing$email_verified[1]
      email_source <- existing$email_source[1]
    }
    if (isTRUE(rec$enrich_only)) {
      # Directory enrichment fills only empty fields — never clobbers the
      # unix/Slurm attributes the node agent owns.
      DBI::dbExecute(con, paste0(
        "UPDATE users SET ",
        "display_name=COALESCE(NULLIF(?,''),display_name), ",
        "email=?, email_verified=?, email_source=?, ",
        "title=COALESCE(NULLIF(?,''),title), ",
        "department=COALESCE(NULLIF(?,''),department), ",
        # Node-observed uid (telemetry/agent) fills only when empty —
        # a real verified uid is never overwritten by a weaker source.
        "uid=COALESCE(?,uid), ",
        "directory_source=?, ldap_dn=COALESCE(?,ldap_dn), ",
        "synced_at=?, sync_status=?, updated_at=? ",
        "WHERE canonical_user_id=?"),
        list(cops_users_na(rec$display_name), cops_users_na(email),
             email_verified, cops_users_na(email_source),
             cops_users_na(rec$title), cops_users_na(rec$department),
             cops_users_naint(rec$uid),
             cops_or_dash(rec$directory_source, ""),
             cops_users_na(rec$ldap_dn),
             now, cops_or_dash(rec$sync_status, "ok"), now, cuid))
    } else {
    # A username-shaped display_name (NSS with no gecos) is a fallback,
    # not a fact — it must not overwrite a real stored name.
    DBI::dbExecute(con, paste0(
      "UPDATE users SET display_name=CASE WHEN NULLIF(?,'') IS NULL ",
      "OR lower(?)=lower(network_id) THEN display_name ELSE ? END, ",
      "email=?, email_verified=?, ",
      "email_source=?, title=?, department=?, uid=?, gid=?, primary_group=?, ",
      "groups_json=?, slurm_json=?, clusters_json=?, directory_source=?, ",
      "ldap_dn=COALESCE(?,ldap_dn), ",
      "synced_at=?, sync_status=?, training_json=?, updated_at=? ",
      "WHERE canonical_user_id=?"),
      list(cops_users_na(rec$display_name),
           cops_users_na(rec$display_name),
           cops_users_na(rec$display_name),
           cops_users_na(email),
           email_verified, cops_users_na(email_source),
           cops_users_na(rec$title), cops_users_na(rec$department),
           cops_users_naint(rec$uid), cops_users_naint(rec$gid),
           cops_users_na(rec$primary_group),
           cops_or_dash(rec$groups_json, "[]"),
           cops_or_dash(rec$slurm_json, "[]"),
           cops_or_dash(rec$clusters_json, "[]"),
           cops_or_dash(rec$directory_source, ""),
           cops_users_na(rec$ldap_dn),
           now, cops_or_dash(rec$sync_status, "ok"),
           cops_or_dash(rec$training_json, "{}"), now, cuid))
    }
  } else {
    DBI::dbExecute(con, paste0(
      "INSERT INTO users (canonical_user_id, network_id, display_name, ",
      "email, email_verified, email_source, title, department, uid, gid, ",
      "primary_group, groups_json, slurm_json, clusters_json, ",
      "directory_source, ldap_dn, synced_at, sync_status, training_json, ",
      "created_at, updated_at) ",
      "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
      list(cuid, rec$network_id, cops_users_na(rec$display_name),
           cops_users_na(email), email_verified,
           cops_users_na(email_source), cops_users_na(rec$title),
           cops_users_na(rec$department), cops_users_naint(rec$uid),
           cops_users_naint(rec$gid),
           cops_users_na(rec$primary_group),
           cops_or_dash(rec$groups_json, "[]"),
           cops_or_dash(rec$slurm_json, "[]"),
           cops_or_dash(rec$clusters_json, "[]"),
           cops_or_dash(rec$directory_source, ""),
           cops_users_na(rec$ldap_dn), now,
           cops_or_dash(rec$sync_status, "ok"),
           cops_or_dash(rec$training_json, "{}"), now, now))
  }
  cuid
}

#' Record one verified identity-source observation (agent NSS on a node,
#' institutional LDAP, or local NSS).  Provenance rows are keyed
#' (canonical_user_id, source, cluster, node) and refreshed on sync.
cops_user_identity_link <- function(canonical_user_id, source,
                                    cluster = NULL, node = NULL,
                                    uid = NULL, gid = NULL,
                                    groups = character(0)) {
  if (!nzchar(cops_or_dash(canonical_user_id, ""))) return(invisible(FALSE))
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  DBI::dbExecute(con, paste0(
    "INSERT INTO user_identities (canonical_user_id, cluster, node, ",
    "source, uid, gid, groups_json, synced_at) ",
    "VALUES (?,?,?,?,?,?,?,?) ",
    "ON CONFLICT(canonical_user_id, cluster, node) DO UPDATE SET ",
    "source=excluded.source, uid=excluded.uid, gid=excluded.gid, ",
    "groups_json=excluded.groups_json, synced_at=excluded.synced_at"),
    list(canonical_user_id,
         cops_or_dash(cluster, ""), cops_or_dash(node, ""),
         cops_or_dash(source, ""), cops_users_naint(uid),
         cops_users_naint(gid),
         jsonlite::toJSON(groups %||% character(0), auto_unbox = TRUE),
         cops_users_now()))
  invisible(TRUE)
}

#' All identity-source rows for a user (NSS per node, LDAP, telemetry).
cops_user_identity_links <- function(canonical_user_id) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  DBI::dbGetQuery(con, paste0(
    "SELECT * FROM user_identities WHERE canonical_user_id = ? ",
    "ORDER BY synced_at DESC"),
    list(canonical_user_id))
}

cops_user_set_email <- function(canonical_user_id, email, verified, source,
                                actor = NULL) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  DBI::dbExecute(con, paste0(
    "UPDATE users SET email=?, email_verified=?, email_source=?, ",
    "updated_at=? WHERE canonical_user_id=?"),
    list(cops_users_na(email), as.integer(isTRUE(verified)),
         cops_or_dash(source, ""),
         cops_users_now(), canonical_user_id))
  invisible(TRUE)
}

# --------------------------------------------------------------------------
# Incidents — reviewed accountability records derived from workload findings.
# --------------------------------------------------------------------------

#' Create (or fetch) the incident for a workload finding.  Repeated
#' telemetry for the same finding is deduplicated via UNIQUE(finding_id).
cops_incident_from_finding <- function(finding, canonical_user_id) {
  cops_users_init()
  fid <- cops_or_dash(finding$fingerprint, finding$finding_id %||% "")
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  have <- DBI::dbGetQuery(con,
    "SELECT * FROM incidents WHERE finding_id = ?",
    list(cops_or_dash(finding$finding_id, fid)))
  if (nrow(have)) return(as.list(have[1, , drop = FALSE]))
  inc_id <- paste0("INC-", substr(as.character(openssl::sha256(
    paste0(cops_or_dash(finding$finding_id, fid), "|", canonical_user_id))),
    1, 12))
  now <- cops_users_now()
  sev <- toupper(cops_or_dash(finding$severity, "INFO"))
  desc <- cops_or_dash(finding$title,
    paste0("Policy ", cops_or_dash(finding$policy_id, "?"),
           " violation on ", cops_or_dash(finding$node, "?")))
  ev_json <- if (is.character(finding$evidence_json)) finding$evidence_json
    else tryCatch(jsonlite::toJSON(finding$evidence %||% list(),
                                   auto_unbox = TRUE),
                  error = function(e) "{}")
  repeats <- DBI::dbGetQuery(con, paste0(
    "SELECT COUNT(*) AS n FROM incidents WHERE canonical_user_id = ? ",
    "AND policy_id = ? AND status = 'confirmed'"),
    list(canonical_user_id, cops_or_dash(finding$policy_id, "")))$n[1]
  ins <- tryCatch(DBI::dbExecute(con, paste0(
    "INSERT INTO incidents (incident_id, canonical_user_id, finding_id, ",
    "policy_id, policy_name, policy_type, severity, status, description, ",
    "cluster, node, measured_value, threshold, duration, impact_summary, ",
    "evidence_json, repeat_count, created_at, updated_at) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
    list(inc_id, canonical_user_id,
         cops_or_dash(finding$finding_id, fid),
         cops_or_dash(finding$policy_id, ""),
         cops_or_dash(finding$policy_name, finding$policy_id %||% ""),
         cops_or_dash(finding$policy_type, ""), sev, "pending", desc,
         cops_users_na(finding$cluster), cops_users_na(finding$node),
         cops_or_dash(finding$measured_value,
                      cops_or_dash(finding$cpu_pct, "")),
         cops_or_dash(finding$threshold, ""),
         cops_or_dash(finding$duration, ""),
         cops_or_dash(finding$impact_summary,
                      "Shared-node resource policy impact."),
         ev_json, as.integer(repeats) + 1L, now, now)),
    error = function(e) e)
  if (inherits(ins, "error")) {
    # UNIQUE(finding_id) collision — a racing registration won; return the
    # row that exists now.  Any other DB error is re-raised.
    have <- DBI::dbGetQuery(con,
      "SELECT * FROM incidents WHERE finding_id = ?",
      list(cops_or_dash(finding$finding_id, fid)))
    if (nrow(have)) return(as.list(have[1, , drop = FALSE]))
    stop(ins)
  }
  cops_incident_get(inc_id)
}

#' Conditional status transition: updates the row only while it still sits
#' in one of `from` — the atomic claim that prevents double review,
#' double counter increments, and double credit effects.
# NOTE: named cops_user_incident_transition — incident_engine.R already
# owns cops_incident_transition() (rule/observation signature) and it is
# sourced after this file, so the names must not collide.
cops_user_incident_transition <- function(incident_id, from, to,
                                          fields = list()) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  fields$status <- to
  fields$updated_at <- cops_users_now()
  sets <- paste0(names(fields), " = ?", collapse = ", ")
  ph <- paste(rep("?", length(from)), collapse = ",")
  n <- DBI::dbExecute(con, paste0(
    "UPDATE incidents SET ", sets,
    " WHERE incident_id = ? AND status IN (", ph, ")"),
    c(lapply(unname(fields), cops_users_na),
      list(incident_id), as.list(from)))
  isTRUE(as.integer(n) > 0L)
}

cops_incident_get <- function(incident_id) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  row <- DBI::dbGetQuery(con,
    "SELECT * FROM incidents WHERE incident_id = ?",
    list(incident_id))
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}


cops_incident_list <- function(canonical_user_id = NULL, status = NULL,
                               limit = 200) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  sql <- "SELECT * FROM incidents WHERE 1=1"
  params <- list()
  if (!is.null(canonical_user_id)) {
    sql <- paste0(sql, " AND canonical_user_id = ?")
    params <- c(params, list(canonical_user_id))
  }
  if (!is.null(status)) {
    sql <- paste0(sql, " AND status = ?")
    params <- c(params, list(status))
  }
  sql <- paste0(sql, " ORDER BY created_at DESC LIMIT ?")
  params <- c(params, list(as.integer(limit)))
  DBI::dbGetQuery(con, sql, params)
}

cops_incident_set_status <- function(incident_id, status, fields = list()) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  fields$status <- status
  fields$updated_at <- cops_users_now()
  sets <- paste0(names(fields), " = ?", collapse = ", ")
  DBI::dbExecute(con,
    paste0("UPDATE incidents SET ", sets, " WHERE incident_id = ?"),
    c(lapply(unname(fields), cops_users_na), list(incident_id)))
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# Group reliability aggregates (Phase 6) — operational performance per verified
# membership group, never personal compliance.  Small groups are suppressed so
# aggregates can never single out an individual.

COPS_GROUP_MIN_MEMBERS <- 5L

#' Aggregate confirmed incidents and credit over each verified membership
#' group (from user_identities groups_json + agent/NSS group claims).
#' Rates are per member — the fleet lacks a per-group job-hours denominator
#' today, so the standardized unit is incidents-per-member, which is
#' scale-free and fair.  Groups below COPS_GROUP_MIN_MEMBERS are reported
#' suppressed rather than exposed.
cops_reputation_groups <- function() {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  rows <- DBI::dbGetQuery(con, paste0(
    "SELECT canonical_user_id, groups_json FROM user_identities ",
    "WHERE source IN ('agent_nss','local_nss')"))
  members <- list()
  if (nrow(rows)) for (i in seq_len(nrow(rows))) {
    gs <- tryCatch(jsonlite::fromJSON(rows$groups_json[i]),
                   error = function(e) character(0))
    for (g in unique(gs))
      members[[g]] <- unique(c(members[[g]], rows$canonical_user_id[i]))
  }
  out <- lapply(names(members), function(g) {
    ids <- members[[g]]
    n <- length(ids)
    if (n < COPS_GROUP_MIN_MEMBERS)
      return(list(group = g, members = n, suppressed = TRUE,
                  confirmed_incidents = NA_integer_,
                  incidents_per_member = NA_real_,
                  mean_credit = NA_real_))
    ph <- paste(rep("?", n), collapse = ",")
    agg <- DBI::dbGetQuery(con, paste0(
      "SELECT COUNT(*) inc, AVG(u.reputation_credit) mc ",
      "FROM users u LEFT JOIN incidents i ",
      "ON i.canonical_user_id = u.canonical_user_id ",
      "AND i.status IN ('confirmed','upheld') ",
      "WHERE u.canonical_user_id IN (", ph, ")"), as.list(ids))
    credits <- DBI::dbGetQuery(con, paste0(
      "SELECT reputation_credit FROM users WHERE canonical_user_id IN (",
      ph, ")"), as.list(ids))
    list(group = g, members = n, suppressed = FALSE,
         confirmed_incidents = as.integer(agg$inc[1] %||% 0L),
         incidents_per_member = round(
           (agg$inc[1] %||% 0) / n, 3),
         mean_credit = round(mean(credits$reputation_credit,
                                  na.rm = TRUE), 1))
  })
  out[order(vapply(out, function(x) x$group, character(1)))]
}

#' One user's operational picture: findings, incidents, ledger, notices.
cops_user_activity <- function(canonical_user_id, limit = 50) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  inc <- DBI::dbGetQuery(con, paste0(
    "SELECT incident_id, finding_id, policy_id, severity, status, node, ",
    "created_at, confirmed_at FROM incidents WHERE canonical_user_id = ? ",
    "ORDER BY created_at DESC LIMIT ?"),
    list(canonical_user_id, as.integer(limit)))
  notices <- DBI::dbGetQuery(con, paste0(
    "SELECT notice_id, template_id, notice_severity, credit_before, ",
    "credit_after, origin, status, queued_at FROM user_notice_log ",
    "WHERE canonical_user_id = ? ORDER BY queued_at DESC LIMIT ?"),
    list(canonical_user_id, as.integer(limit)))
  list(incidents = inc, notices = notices,
       ledger = cops_credit_history(canonical_user_id, limit))
}

#' Reputation summary: balance, category, counts, active policy version.
cops_user_reputation <- function(canonical_user_id) {
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(NULL)
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  agg <- DBI::dbGetQuery(con, paste0(
    "SELECT status, COUNT(*) n FROM incidents WHERE canonical_user_id = ? ",
    "GROUP BY status"), list(canonical_user_id))
  counts <- as.list(setNames(agg$n, agg$status))
  list(canonical_user_id = canonical_user_id,
       credit = as.integer(user$reputation_credit),
       category = cops_reputation_category(user$reputation_credit),
       confirmed_violations = as.integer(user$confirmed_violations),
       incident_counts = counts,
       policy_version = tryCatch(cops_reputation_policy_version(),
                                 error = function(e) NULL),
       policy_mode = cops_reputation_cfg()$mode)
}
