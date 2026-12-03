# =============================================================================
# R/workload_store.R — login-node workload samples + findings (SQLite)
#
# Samples land from the scheduled cops-workload-poll sweep; the evaluator
# (R/workload_policy.R) turns them into findings.  Readers honour
# `reveal_users` — the service layer decides from the caller's
# capabilities, the store masks `user` and structured evidence identities to
# "uid:<n>" when FALSE; source evidence and authorized reads stay unchanged.
# `comm` (executable name, never argv) stays visible in both modes.
# =============================================================================

cops_workload_db_path <- function() {
  tryCatch(cops_or_dash(cops_site()$workload_db, ""),
           error = function(e) "")
}

cops_workload_db <- function() {
  path <- cops_workload_db_path()
  if (!nzchar(path)) return(NULL)
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  con <- cops_sqlite_open(path)
  cops_workload_init_db(con)
  con
}

#' Idempotent schema — workload_schema carries the version row.
cops_workload_init_db <- function(con) {
  if (is.null(con)) return(invisible(FALSE))
  DBI::dbExecute(con, paste0(
    "CREATE TABLE IF NOT EXISTS workload_schema (",
    "key TEXT PRIMARY KEY, value TEXT)"))
  ver <- tryCatch(DBI::dbGetQuery(con,
    "SELECT value FROM workload_schema WHERE key = 'version'"),
    error = function(e) data.frame())
  stmts <- c(
    paste0("CREATE TABLE IF NOT EXISTS workload_samples (",
           "sample_id INTEGER PRIMARY KEY AUTOINCREMENT, ",
           "node TEXT, collected_at TEXT, ok INTEGER, ",
           "error_code TEXT, load1 REAL, ncpu INTEGER, ",
           "memory_used_pct REAL, session_count INTEGER, ",
           "user_count INTEGER, gpu_json TEXT)"),
    "CREATE INDEX IF NOT EXISTS idx_ws_node ON workload_samples(node, collected_at)",
    # Every paged users/processes read joins on MAX(sample_id) per node
    # over ok=1 — at retention scale that subquery scans all history
    # per page turn.  This index keeps it an index-only range scan.
    "CREATE INDEX IF NOT EXISTS idx_ws_ok_node_sid ON workload_samples(ok, node, sample_id)",
    paste0("CREATE TABLE IF NOT EXISTS workload_users (",
           "sample_id INTEGER, node TEXT, collected_at TEXT, ",
           "user TEXT, uid INTEGER, processes INTEGER, ",
           "cpu_pct REAL, rss_bytes REAL, sessions INTEGER)"),
    "CREATE INDEX IF NOT EXISTS idx_wu_sample ON workload_users(sample_id)",
    paste0("CREATE TABLE IF NOT EXISTS workload_processes (",
           "sample_id INTEGER, node TEXT, collected_at TEXT, ",
           "user TEXT, uid INTEGER, pid INTEGER, ppid INTEGER, ",
           "comm TEXT, cpu_pct REAL, rss_bytes REAL, elapsed_s REAL, ",
           "classification TEXT, confidence TEXT, workload TEXT)"),
    "CREATE INDEX IF NOT EXISTS idx_wp_sample ON workload_processes(sample_id)",
    "CREATE INDEX IF NOT EXISTS idx_wp_node ON workload_processes(node, collected_at)",
    paste0("CREATE TABLE IF NOT EXISTS workload_findings (",
           "finding_id TEXT PRIMARY KEY, policy_id TEXT, policy_type TEXT, ",
           "node TEXT, user TEXT, uid INTEGER, pid INTEGER, comm TEXT, ",
           "state TEXT, severity TEXT, first_seen TEXT, last_seen TEXT, ",
           "trigger_at TEXT, resolved_at TEXT, occurrences INTEGER, ",
           "evidence_json TEXT, fingerprint TEXT, event_id TEXT, ",
           "ack_by TEXT, ack_at TEXT, ack_note TEXT, ",
           "suppressed_until TEXT, suppressed_by TEXT, ",
           "dry_run INTEGER, recovering_since TEXT, ",
           "evaluation_detail TEXT)"),
    "CREATE INDEX IF NOT EXISTS idx_wf_node_state ON workload_findings(node, state)",
    "CREATE INDEX IF NOT EXISTS idx_wf_fingerprint ON workload_findings(fingerprint)",
    "CREATE INDEX IF NOT EXISTS idx_wf_last_seen ON workload_findings(last_seen)")
  for (s in stmts) try(DBI::dbExecute(con, s), silent = TRUE)
  # Column migrations for databases created before the workload column.
  wp_cols <- tryCatch(
    DBI::dbGetQuery(con, "PRAGMA table_info(workload_processes)")$name,
    error = function(e) character(0))
  if (length(wp_cols) && !("workload" %in% wp_cols))
    try(DBI::dbExecute(con,
      "ALTER TABLE workload_processes ADD COLUMN workload TEXT"),
      silent = TRUE)
  if (!is.data.frame(ver) || !nrow(ver)) {
    DBI::dbExecute(con,
      "INSERT INTO workload_schema (key, value) VALUES ('version','1')")
  }
  invisible(TRUE)
}

#' Insert one sample row set.  `user_activity` is the agent payload
#' (users/active_users/session counts), `processes` the /processes rows,
#' `snapshot_node` the merged-snapshot record for load/mem/gpu context.
#' Returns the new sample_id.
cops_workload_record_sample <- function(node, payload_ok, user_activity,
                                        processes, snapshot_node = NULL,
                                        con = NULL, error_code = "",
                                        collected_at = NULL,
                                        classifications = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  at <- collected_at %||%
    format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  sn <- snapshot_node %||% list()
  users <- user_activity$users %||% list()
  DBI::dbExecute(con, paste0(
    "INSERT INTO workload_samples ",
    "(node, collected_at, ok, error_code, load1, ncpu, ",
    "memory_used_pct, session_count, user_count, gpu_json) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?)"), params = list(
    as.character(node), at, if (isTRUE(payload_ok)) 1L else 0L,
    as.character(error_code %||% ""),
    suppressWarnings(as.numeric(sn$load1 %||% sn$load$l1 %||% NA)),
    suppressWarnings(as.integer(sn$ncpu %||% sn$cpu$cores %||% NA)),
    suppressWarnings(as.numeric(sn$memory_used_pct %||%
                                  sn$memory$used_pct %||% NA)),
    # session_count arrives as a count; the sessions fallback is a list of
    # session objects.  active_users is a username list on the real agent
    # payload but a bare count in older shapes — take length() then.
    # Payloads that carry only the per-user row list still yield honest
    # counts: sum each row's session tally / count the rows, so the KPI
    # never disagrees with the users table below it.
    suppressWarnings(as.integer(
      if (is.numeric(user_activity$session_count))
        user_activity$session_count
      else if (!is.null(user_activity$sessions))
        length(user_activity$sessions)
      else if (length(users))
        sum(vapply(users, function(u)
          suppressWarnings(as.integer(u$sessions %||% 0L)), integer(1)))
      else NA)),
    suppressWarnings(as.integer(
      if (is.numeric(user_activity$active_users))
        user_activity$active_users
      else if (!is.null(user_activity$active_users))
        length(user_activity$active_users)
      else if (length(users)) length(users) else NA)),
    tryCatch({ g <- sn$gpu %||% NULL
               if (is.null(g)) NA_character_ else
                 as.character(jsonlite::toJSON(g, auto_unbox = TRUE)) },
             error = function(e) NA_character_)))
  sid <- DBI::dbGetQuery(con, "SELECT last_insert_rowid() AS id")$id[1]
  # Per-user session tallies: agents report `sessions` as a flat list of
  # {user, tty, ...} objects and (older builds) no per-user count at all.
  # Tally the list so the Sessions column carries real data; only applied
  # when the payload actually carries the sessions key — a missing key
  # stays NA ("not reported"), never a fabricated 0.
  sess_known <- !is.null(user_activity$sessions)
  sess_tally <- list()
  if (sess_known && length(user_activity$sessions)) {
    sn <- vapply(user_activity$sessions, function(s)
      cops_or_dash(s$user %||% s$username %||% "", ""), character(1))
    sn <- sn[nzchar(sn)]
    if (length(sn)) {
      tb <- table(sn)
      sess_tally <- as.list(setNames(as.integer(tb), names(tb)))
    }
  }
  for (u in users) {
    uname <- cops_or_dash(u$user %||% u$username, "")
    DBI::dbExecute(con, paste0(
      "INSERT INTO workload_users ",
      "(sample_id, node, collected_at, user, uid, processes, ",
      "cpu_pct, rss_bytes, sessions) VALUES (?,?,?,?,?,?,?,?,?)"),
      params = list(sid, as.character(node), at, uname,
        suppressWarnings(as.integer(u$uid %||% NA)),
        suppressWarnings(as.integer(u$processes %||% u$nproc %||% NA)),
        suppressWarnings(as.numeric(u$cpu_pct %||% NA)),
        suppressWarnings(as.numeric(u$rss_bytes %||% u$mem_bytes %||% NA)),
        suppressWarnings(as.integer(
          u$sessions %||%
          (if (sess_known) sess_tally[[uname]] %||% 0L else NA)))))
  }
  procs <- processes %||% list()
  if (is.data.frame(procs)) procs <- split(procs, seq_len(nrow(procs)))
  for (p in procs) {
    p <- as.list(p)
    pid <- suppressWarnings(as.integer(p$pid %||% NA))
    cls <- if (!is.null(classifications) && !is.na(pid)) {
      hit <- classifications[vapply(classifications, function(x)
        identical(as.integer(x$pid), pid), logical(1))]
      if (length(hit)) hit[[1L]] else list(classification = "unknown",
                                           confidence = "", workload = "")
    } else list(classification = "unknown", confidence = "", workload = "")
    DBI::dbExecute(con, paste0(
      "INSERT INTO workload_processes ",
      "(sample_id, node, collected_at, user, uid, pid, ppid, comm, ",
      "cpu_pct, rss_bytes, elapsed_s, classification, confidence, ",
      "workload) ",
      "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)"), params = list(
      sid, as.character(node), at,
      cops_or_dash(p$user %||% p$username, ""),
      suppressWarnings(as.integer(p$uid %||% NA)),
      pid,
      suppressWarnings(as.integer(p$ppid %||% NA)),
      cops_or_dash(p$comm %||% p$command %||% p$name, ""),
      suppressWarnings(as.numeric(p$cpu_pct %||% p$cpu %||% NA)),
      suppressWarnings(as.numeric(p$rss_bytes %||% p$rss %||% NA)),
      suppressWarnings(as.numeric(p$elapsed_s %||% p$elapsed %||% NA)),
      cops_or_dash(cls$classification, "unknown"),
      cops_or_dash(cls$confidence, ""),
      cops_or_dash(cls$workload, "")))
  }
  # Process rows are a current-state projection — every reader joins on
  # MAX(sample_id) per node over ok=1 samples, so older samples' per-PID
  # rows are write-only (history already lives in workload_users' per-user
  # aggregates).  Bound the table to ~one sample's rows per node instead
  # of all of history — only on ok samples, so a failed sweep never
  # blanks the node's last-known process list.
  if (isTRUE(payload_ok)) {
    DBI::dbExecute(con,
      paste0("DELETE FROM workload_processes WHERE node = ? ",
             "AND sample_id != ?"),
      params = list(as.character(node), sid))
  }
  sid
}

#' Retention sweep — drops samples (with their users/processes rows) and
#' resolved findings older than the configured windows.
cops_workload_prune <- function(cfg = NULL, con = NULL, now = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  cfg <- cfg %||% tryCatch(cops_workload_policies(),
                           error = function(e) list())
  days_s <- suppressWarnings(as.integer(
    cfg$retention$samples_days %||% 7L))
  days_f <- suppressWarnings(as.integer(
    cfg$retention$findings_days %||% 90L))
  if (!is.finite(days_s) || days_s < 1L) days_s <- 7L
  if (!is.finite(days_f) || days_f < 1L) days_f <- 90L
  ref <- now %||% Sys.time()
  if (!inherits(ref, "POSIXct"))
    ref <- suppressWarnings(tryCatch(as.POSIXct(ref, tz = "UTC"),
      error = function(e) Sys.time()))
  cut_s <- format(ref - days_s * 86400,
                  "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cut_f <- format(ref - days_f * 86400,
                  "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  old <- DBI::dbGetQuery(con,
    "SELECT sample_id FROM workload_samples WHERE collected_at < ?",
    params = list(cut_s))$sample_id
  if (length(old)) {
    ids <- paste(rep("?", length(old)), collapse = ",")
    prm <- as.list(old)
    DBI::dbExecute(con, sprintf(
      "DELETE FROM workload_users WHERE sample_id IN (%s)", ids), prm)
    DBI::dbExecute(con, sprintf(
      "DELETE FROM workload_processes WHERE sample_id IN (%s)", ids), prm)
    DBI::dbExecute(con, sprintf(
      "DELETE FROM workload_samples WHERE sample_id IN (%s)", ids), prm)
  }
  DBI::dbExecute(con, paste0(
    "DELETE FROM workload_findings WHERE state = 'resolved' ",
    "AND COALESCE(resolved_at, last_seen) < ?"),
    params = list(cut_f))
  invisible(list(samples_pruned = length(old)))
}

#' Latest sample per node — ok and failed rows alike, so freshness
#' surfaces can show UNREACHABLE instead of silently reverting to the
#' last good sample.  Per-user/process readers join their own
#' MAX(sample_id) WHERE ok=1 subquery for the last *good* sample.
cops_workload_latest_nodes <- function(con = NULL, nodes = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  df <- tryCatch(DBI::dbGetQuery(con, paste0(
    "SELECT s.* FROM workload_samples s JOIN (",
    "SELECT node, MAX(collected_at) mx FROM workload_samples ",
    "GROUP BY node) m ON s.node = m.node AND s.collected_at = m.mx")),
    error = function(e) data.frame())
  if (!is.null(nodes) && is.data.frame(df) && nrow(df))
    df <- df[df$node %in% nodes, , drop = FALSE]
  df
}

#' Per-user rows across the latest ok sample per node (masked when
#' reveal_users is FALSE).  `params` carries node/q/sort/direction/
#' cursor/limit; q matches user or uid.  The masked "user" sort keys on
#' uid so signed cursors never carry a real username.
cops_workload_users_page <- function(con = NULL, node = NULL,
                                     reveal_users = FALSE,
                                     params = list()) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  node <- cops_or_dash(params$node %||% node, "")
  wh <- "1=1"; pr <- list()
  if (nzchar(node)) { wh <- "u.node = ?"; pr <- list(as.character(node)) }
  q <- trimws(cops_or_dash(params$q, ""))
  if (nzchar(q)) {
    like <- paste0("%", q, "%")
    if (isTRUE(reveal_users)) {
      wh <- paste0(wh, " AND u.user LIKE ?")
      pr <- c(pr, list(like))
    } else {
      wh <- paste0(wh, " AND CAST(u.uid AS TEXT) LIKE ?")
      pr <- c(pr, list(like))
    }
  }
  sort_map <- c(user = if (isTRUE(reveal_users)) "u.user" else "u.uid",
                node = "u.node", sessions = "u.sessions",
                processes = "u.processes", cpu_pct = "u.cpu_pct",
                rss_bytes = "u.rss_bytes")
  sort <- cops_or_dash(params$sort, "cpu_pct")
  if (!sort %in% names(sort_map)) sort <- "cpu_pct"
  dir <- tolower(cops_or_dash(params$direction, "desc"))
  if (!dir %in% c("asc", "desc")) dir <- "desc"
  exprs <- c(unname(sort_map[[sort]]), "u.rowid")
  dirs <- c(dir, "asc")
  page <- cops_paginate(con, select = "u.*",
    from = paste0("workload_users u JOIN (",
      "SELECT node, MAX(sample_id) mx FROM workload_samples s ",
      "WHERE ok = 1 GROUP BY node) m ON u.node = m.node ",
      "AND u.sample_id = m.mx"),
    where = wh, params = pr,
    sort_exprs = exprs, dirs = dirs,
    cursor_fields = c(
      if (grepl("u\\.uid$", exprs[1L])) "uid"
      else sub("^u\\.", "", exprs[1L]),
      "rowid"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(FALSE, FALSE))
  if (!isTRUE(reveal_users) && nrow(page$rows))
    page$rows$user <- sprintf("uid:%s", ifelse(is.na(page$rows$uid), "?",
                                             page$rows$uid))
  page
}

#' Process rows for the latest ok sample per node.  `params` carries
#' node/classification/q/min_cpu/sort/direction/cursor/limit; q matches
#' comm or uid.  Rows carry finding_state — the newest non-resolved
#' finding for that node+pid+uid, when one exists.
cops_workload_processes_page <- function(con = NULL, node = NULL,
                                         classification = NULL,
                                         reveal_users = FALSE,
                                         params = list()) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  node <- cops_or_dash(params$node %||% node, "")
  classification <- cops_or_dash(params$classification %||% classification, "")
  wh <- "1=1"; pr <- list()
  if (nzchar(node)) {
    wh <- "p.node = ?"; pr <- list(as.character(node))
  }
  if (nzchar(classification)) {
    wh <- paste0(wh, " AND p.classification = ?")
    pr <- c(pr, list(as.character(classification)))
  }
  pid_f <- suppressWarnings(as.integer(params$pid %||% NA))
  if (is.finite(pid_f)) {
    wh <- paste0(wh, " AND p.pid = ?")
    pr <- c(pr, list(pid_f))
  }
  q <- trimws(cops_or_dash(params$q, ""))
  if (nzchar(q)) {
    like <- paste0("%", q, "%")
    wh <- if (isTRUE(reveal_users))
      paste0(wh, " AND (p.comm LIKE ? OR p.user LIKE ?)")
    else paste0(wh, " AND p.comm LIKE ?")
    pr <- c(pr, rep(list(like), if (isTRUE(reveal_users)) 2L else 1L))
  }
  min_cpu <- suppressWarnings(as.numeric(params$min_cpu %||% NA))
  if (is.finite(min_cpu) && min_cpu > 0) {
    wh <- paste0(wh, " AND p.cpu_pct >= ?"); pr <- c(pr, list(min_cpu))
  }
  sort_map <- c(user = if (isTRUE(reveal_users)) "p.user" else "p.uid",
                node = "p.node", pid = "p.pid", comm = "p.comm",
                cpu_pct = "p.cpu_pct", rss_bytes = "p.rss_bytes",
                elapsed_s = "p.elapsed_s",
                classification = "p.classification")
  sort <- cops_or_dash(params$sort, "cpu_pct")
  if (!sort %in% names(sort_map)) sort <- "cpu_pct"
  dir <- tolower(cops_or_dash(params$direction, "desc"))
  if (!dir %in% c("asc", "desc")) dir <- "desc"
  exprs <- c(unname(sort_map[[sort]]), "p.rowid")
  page <- cops_paginate(con, select = paste0(
      "p.*, (SELECT wf.state FROM workload_findings wf ",
      "WHERE wf.node = p.node AND wf.pid = p.pid AND wf.uid = p.uid ",
      "AND wf.state != 'resolved' ORDER BY wf.last_seen DESC LIMIT 1) ",
      "AS finding_state"),
    from = paste0("workload_processes p JOIN (",
      "SELECT node, MAX(sample_id) mx FROM workload_samples s ",
      "WHERE ok = 1 GROUP BY node) m ON p.node = m.node ",
      "AND p.sample_id = m.mx"),
    where = wh, params = pr,
    sort_exprs = exprs, dirs = c(dir, "asc"),
    cursor_fields = c(
      if (grepl("p\\.uid$", exprs[1L])) "uid"
      else sub("^p\\.", "", exprs[1L]),
      "rowid"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(FALSE, FALSE))
  if (!isTRUE(reveal_users) && nrow(page$rows))
    page$rows$user <- sprintf("uid:%s", ifelse(is.na(page$rows$uid), "?",
                                             page$rows$uid))
  page
}

# Mask only structured identity fields, including nested objects/arrays. SQLite
# edits the original JSON so unrelated numbers never round-trip through R's
# double parser. No source row or free-form prose is rewritten.
.cops_workload_mask_evidence <- function(evidence, uid, con) {
  raw <- cops_or_dash(evidence, "{}")
  if (!isTRUE(jsonlite::validate(raw))) return("{}")
  tryCatch({
    tree <- DBI::dbGetQuery(con, paste0(
      "SELECT id, parent, CAST(key AS TEXT) key, fullkey, type, CAST(atom AS TEXT) atom ",
      "FROM json_tree(?)"), params = list(raw))
    keys <- tolower(as.character(tree$key))
    identities <- which(keys %in% c("user", "username"))
    if (!length(identities)) return(raw)
    # json_set resolves the first matching key. Duplicate/escaped-equivalent
    # paths are ambiguous, so never return a potentially unmasked sibling.
    if (anyDuplicated(tree$fullkey) ||
        anyDuplicated(paste(tree$parent, tree$key)))
      return("{}")
    handles <- rep(paste0("uid:", cops_or_dash(uid, "?")), nrow(tree))
    for (i in seq_len(nrow(tree))) {
      parent <- match(tree$parent[i], tree$id)
      if (!is.na(parent)) handles[i] <- handles[parent]
      if (!identical(tree$type[i], "object")) next
      local <- which(tree$parent == tree$id[i] & keys %in% "uid" &
        tree$type %in% c("integer", "text") &
        !is.na(tree$atom) & grepl("^[0-9]+$", tree$atom))
      if (length(local)) handles[i] <- paste0("uid:", tree$atom[tail(local, 1L)])
    }
    # Children first: replacing an identity object must not leave a later
    # descendant edit able to recreate its private fields.
    for (i in rev(identities)) {
      parent <- match(tree$parent[i], tree$id)
      handle <- if (is.na(parent)) handles[i] else handles[parent]
      raw <- DBI::dbGetQuery(con, "SELECT json_set(?, ?, ?) evidence",
        params = list(raw, tree$fullkey[i], handle))$evidence[[1L]]
    }
    raw
  }, error = function(e) "{}")
}

#' Findings with optional node/state/policy filters — keyset paginated on
#' (last_seen, finding_id).
cops_workload_findings_page <- function(con = NULL, params = list(),
                                        reveal_users = FALSE) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  wh <- character(0); pr <- list()
  add <- function(clause, ...) {
    wh <<- c(wh, clause); pr <<- c(pr, list(...))
  }
  if (nzchar(cops_or_dash(params$node, "")))
    add("node = ?", as.character(params$node))
  state <- cops_or_dash(params$state, "")
  if (nzchar(state)) {
    if (identical(state, "active"))
      add("state IN ('pending','firing','recovering')")
    else if (state %in% c("pending", "firing", "recovering",
                          "acknowledged", "suppressed", "resolved"))
      add("state = ?", state)
  }
  if (nzchar(cops_or_dash(params$severity, "")) &&
      params$severity %in% c("INFO", "WARNING", "HIGH", "CRITICAL"))
    add("severity = ?", as.character(params$severity))
  if (nzchar(cops_or_dash(params$policy_id, "")))
    add("policy_id = ?", as.character(params$policy_id))
  since <- cops_or_dash(params$since, "")
  if (nzchar(since)) add("last_seen >= ?", as.character(since))
  q <- trimws(cops_or_dash(params$q, ""))
  if (nzchar(q)) {
    like <- paste0("%", q, "%")
    if (isTRUE(reveal_users)) {
      wh <- c(wh, paste0("(node LIKE ? OR policy_id LIKE ? OR comm LIKE ? ",
                         "OR user LIKE ? OR evidence_json LIKE ? ",
                         "OR CAST(uid AS TEXT) LIKE ?)"))
      pr <- c(pr, rep(list(like), 6L))
    } else {
      # Remove structured identities from the search document before keyset
      # pagination. SQLite keeps all other JSON literals intact, including
      # numeric precision, so existing visible-evidence LIKE queries work.
      # Unknown/malformed paths fail closed instead of matching private data.
      visible_evidence <- paste0(
        "EXISTS (WITH RECURSIVE source(value) AS (SELECT CASE ",
        "WHEN json_valid(evidence_json) THEN evidence_json ELSE '{}' END), ",
        "paths AS (SELECT id, fullkey FROM source, json_tree(source.value) ",
        "WHERE LOWER(CAST(key AS TEXT)) IN ('user','username')), ",
        "clean(id, value) AS (SELECT 0, value FROM source UNION ALL ",
        "SELECT (SELECT MIN(id) FROM paths WHERE id > clean.id), ",
        "json_remove(clean.value, (SELECT fullkey FROM paths ",
        "WHERE id > clean.id ORDER BY id LIMIT 1)) FROM clean ",
        "WHERE EXISTS (SELECT 1 FROM paths WHERE id > clean.id)) ",
        "SELECT 1 FROM clean WHERE NOT EXISTS ",
        "(SELECT 1 FROM paths WHERE id > clean.id) AND value LIKE ? ",
        "AND NOT EXISTS (SELECT 1 FROM json_tree(clean.value) ",
        "WHERE LOWER(CAST(key AS TEXT)) IN ('user','username')))")
      wh <- c(wh, paste0("(node LIKE ? OR policy_id LIKE ? OR comm LIKE ? ",
                         "OR ", visible_evidence, " ",
                         "OR ('uid:' || COALESCE(CAST(uid AS TEXT),'?')) LIKE ?)"))
      pr <- c(pr, rep(list(like), 5L))
    }
  }
  where <- if (length(wh)) paste(wh, collapse = " AND ") else ""
  sort_map <- c(last_seen = "last_seen", first_seen = "first_seen",
                severity = "severity", node = "node")
  sort <- cops_or_dash(params$sort, "last_seen")
  if (!sort %in% names(sort_map)) sort <- "last_seen"
  dir <- tolower(cops_or_dash(params$direction, "desc"))
  if (!dir %in% c("asc", "desc")) dir <- "desc"
  page <- cops_paginate(con, select = "*",
    from = "workload_findings", where = where, params = pr,
    sort_exprs = c(unname(sort_map[[sort]]), "finding_id"),
    dirs = c(dir, "asc"),
    cursor_fields = c(sort, "finding_id"),
    cursor = params$cursor, limit = params$limit,
    null_sentinels = c(FALSE, FALSE))
  if (!isTRUE(reveal_users) && nrow(page$rows)) {
    page$rows$user <- sprintf("uid:%s", ifelse(is.na(page$rows$uid), "?", page$rows$uid))
    page$rows$evidence_json <- vapply(seq_len(nrow(page$rows)), function(i)
      .cops_workload_mask_evidence(page$rows$evidence_json[i],
        page$rows$uid[i], con), character(1))
  }
  if (nrow(page$rows)) {
    ev <- lapply(seq_len(nrow(page$rows)), function(i)
      tryCatch(jsonlite::fromJSON(
        cops_or_dash(page$rows$evidence_json[i], "{}"),
        simplifyVector = TRUE), error = function(e) list()))
    page$rows$measure_label <- vapply(seq_len(nrow(page$rows)),
      function(i) cops_workload_measure_label(
        page$rows$policy_type[i],
        ev[[i]]$measured %||% NA, ev[[i]]$threshold %||% NA),
      character(1))
    page$rows$workload_label <- vapply(seq_len(nrow(page$rows)),
      function(i) cops_or_dash(
        ev[[i]]$workload %||% ev[[i]]$workload_class, "—"),
      character(1))
  }
  page
}

#' Per-user violation rollup for the Overview leaderboards.  Frequency is
#' the count of distinct findings; wall time sums each finding's
#' first_seen → resolved_at|last_seen span.  Masked viewers get uid:N
#' subjects — the same mask the findings table renders.
cops_workload_top_violators <- function(node = NULL, reveal_users = FALSE,
                                        con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  wh <- "1=1"; pr <- list()
  node <- cops_or_dash(node, "")
  if (nzchar(node)) { wh <- "node = ?"; pr <- list(as.character(node)) }
  df <- tryCatch(DBI::dbGetQuery(con, sprintf(paste0(
    "SELECT COALESCE(NULLIF(user, ''), 'uid:' || CAST(uid AS TEXT)) ",
    "  AS subject, uid, COUNT(*) AS findings, ",
    "  COALESCE(SUM(occurrences), 0) AS firings, ",
    "  COALESCE(SUM(MAX(0, CAST(strftime('%%s', COALESCE(resolved_at, ",
    "      last_seen)) AS INTEGER) - CAST(strftime('%%s', first_seen) ",
    "      AS INTEGER))), 0) AS wall_s, ",
    "  MAX(CASE severity WHEN 'CRITICAL' THEN 4 WHEN 'HIGH' THEN 3 ",
    "      WHEN 'WARNING' THEN 2 WHEN 'INFO' THEN 1 ELSE 0 END) AS sev_rank ",
    "FROM workload_findings WHERE %s ",
    "  AND (COALESCE(user, '') != '' OR uid IS NOT NULL) ",
    "GROUP BY subject"), wh),
    params = if (length(pr)) pr else NULL),
    error = function(e) data.frame())
  if (!is.data.frame(df) || !nrow(df)) return(data.frame())
  sev_lbl <- c("—", "INFO", "WARNING", "HIGH", "CRITICAL")
  df$worst_severity <- sev_lbl[pmin(as.integer(df$sev_rank) + 1L, 5L)]
  if (!isTRUE(reveal_users))
    df$subject <- sprintf("uid:%s", ifelse(is.na(df$uid), "?", df$uid))
  df
}

cops_workload_finding <- function(finding_id, con = NULL,
                                  reveal_users = FALSE) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  df <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM workload_findings WHERE finding_id = ?",
    params = list(as.character(finding_id)[1L])),
    error = function(e) data.frame())
  if (!is.data.frame(df) || !nrow(df)) return(NULL)
  if (!isTRUE(reveal_users)) {
    df$user <- sprintf("uid:%s", ifelse(is.na(df$uid), "?", df$uid))
    df$evidence_json <- .cops_workload_mask_evidence(df$evidence_json[1L],
      df$uid[1L], con)
  }
  as.list(df[1L, , drop = FALSE])
}

#' Hourly-bucketed sample aggregates for trend charts.
cops_workload_trend <- function(node, hours = 24L, con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  hrs <- suppressWarnings(as.integer(hours %||% 24L))
  if (!is.finite(hrs) || hrs < 1L || hrs > 24L * 30L) hrs <- 24L
  cut <- format(Sys.time() - hrs * 3600,
                "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  tryCatch(DBI::dbGetQuery(con, sprintf(paste0(
    "SELECT substr(collected_at, 1, 13) AS hour, ",
    "AVG(load1) load1, AVG(memory_used_pct) memory_used_pct, ",
    "AVG(session_count) session_count, AVG(user_count) user_count, ",
    "COUNT(*) samples, SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END) ok ",
    "FROM workload_samples WHERE node = ? AND collected_at >= ? ",
    "GROUP BY hour ORDER BY hour")),
    params = list(as.character(node), cut)),
    error = function(e) data.frame())
}

#' Processes for one node at one sample (evaluator input).
cops_workload_sample_payload <- function(sample_id, con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  users <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM workload_users WHERE sample_id = ?",
    params = list(sample_id)), error = function(e) data.frame())
  procs <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM workload_processes WHERE sample_id = ?",
    params = list(sample_id)), error = function(e) data.frame())
  sample <- tryCatch(DBI::dbGetQuery(con,
    "SELECT * FROM workload_samples WHERE sample_id = ?",
    params = list(sample_id)), error = function(e) data.frame())
  list(sample = if (nrow(sample)) as.list(sample[1L, , drop = FALSE]) else NULL,
       users = users, processes = procs)
}
