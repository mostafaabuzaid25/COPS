# =============================================================================
# reputation.R — Per-user reputation credit engine.
#
# The users.reputation_credit column is the authoritative balance and is only
# ever mutated inside an IMMEDIATE transaction together with its immutable
# credit_ledger row.  Deductions happen only for confirmed incidents and are
# deduplicated per incident via credit_ledger.dedupe_key.
# =============================================================================

COPS_CREDIT_MIN <- 0L
COPS_CREDIT_MAX <- 100L
COPS_CREDIT_START <- 100L
COPS_CREDIT_MAX_DEDUCTION_PER_INCIDENT <- 25L

# Default severity schedule; a reviewed incident may carry an approved
# override, always clamped to the per-incident cap.
COPS_CREDIT_SEVERITY_DEDUCTION <- list(
  INFO = 0L, WARNING = 2L, HIGH = 6L, CRITICAL = 12L)

# Effective scoring rules — site `reputation:` block overrides the spec
# defaults.  Every deduction records the policy version that produced it,
# so the ledger can be reconstructed under historical rules.
cops_reputation_cfg <- function() {
  cfg <- tryCatch(cops_site()$reputation, error = function(e) NULL)
  if (!is.list(cfg)) cfg <- list()
  num <- function(x, d) {
    v <- suppressWarnings(as.numeric(x))
    if (length(v) == 0 || is.na(v)) d else v
  }
  list(
    enabled = !identical(cfg$enabled, FALSE),
    mode = cops_or_dash(cfg$mode, "observe_only"),
    starting_credit = num(cfg$starting_credit, 100),
    minimum_credit = num(cfg$minimum_credit, 0),
    maximum_credit = num(cfg$maximum_credit, 100),
    severity_points = modifyList(
      COPS_CREDIT_SEVERITY_DEDUCTION,
      lapply(cfg$severity_points %||% list(), function(x) as.integer(x))),
    impact_multiplier = c(list(
      policy_breach_only = 1.0, measured_degradation = 1.5,
      confirmed_disruption = 2.0),
      lapply(cfg$impact_multiplier %||% list(), as.numeric)),
    repeat_multiplier = c(list(
      first = 1.0, second = 1.25, third_or_more = 1.5),
      lapply(cfg$repeat_multiplier %||% list(), as.numeric)),
    repeat_window_days = num(cfg$repeat_window_days, 30),
    max_points_per_incident = num(cfg$max_points_per_incident, 25),
    confirmation_required = !identical(cfg$confirmation_required, FALSE),
    automatic_sanctions = isTRUE(cfg$automatic_sanctions),
    recovery = c(list(enabled = TRUE, requires_review = TRUE),
                 cfg$recovery %||% list()))
}

#' Stable version id for the active rule set — identical rules collapse to
#' one version.  `con` reuses the caller's write transaction so the version
#' row can never contend on a second connection under BEGIN IMMEDIATE.
cops_reputation_policy_version <- function(con = NULL) {
  cfg <- cops_reputation_cfg()
  body <- jsonlite::toJSON(cfg[c(
    "severity_points", "impact_multiplier", "repeat_multiplier",
    "repeat_window_days", "max_points_per_incident",
    "starting_credit", "minimum_credit", "maximum_credit")],
    auto_unbox = TRUE)
  ver <- substr(as.character(openssl::sha256(body)), 1, 12)
  own <- is.null(con)
  if (own) {
    cops_users_init()
    con <- cops_users_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
  }
  DBI::dbExecute(con, paste0(
    "INSERT OR IGNORE INTO reputation_policies ",
    "(version, rules_json, active, created_at) VALUES (?,?,1,?)"),
    list(ver, as.character(body), cops_users_now()))
  ver
}

COPS_REPUTATION_CATEGORIES <- list(
  list(min = 90L, label = "Good Standing"),
  list(min = 75L, label = "Advisory"),
  list(min = 50L, label = "Needs Guidance"),
  list(min = 0L,  label = "Administrative Review"))

cops_reputation_category <- function(credit) {
  c <- suppressWarnings(as.integer(credit))
  if (is.na(c)) c <- COPS_CREDIT_START
  for (cat in COPS_REPUTATION_CATEGORIES) {
    if (c >= cat$min) return(cat$label)
  }
  "Administrative Review"
}

#' Transaction failure sentinel — carries a machine-readable reason.
cops_txn_fail <- function(reason, ...) {
  structure(list(), class = "cops_txn_fail", reason = reason, ...)
}
cops_txn_failed <- function(x) is.null(x) || inherits(x, "cops_txn_fail")
cops_txn_reason <- function(x) cops_or_dash(attr(x, "reason"), "failed")

cops_credit_balance <- function(canonical_user_id) {
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(NULL)
  suppressWarnings(as.integer(user$reputation_credit))
}

cops_credit_clamp <- function(v) {
  v <- suppressWarnings(as.integer(round(v)))
  if (is.na(v)) v <- 0L
  max(COPS_CREDIT_MIN, min(COPS_CREDIT_MAX, v))
}

#' Score a confirmed incident: severity base × impact class × repeat count,
#' clamped to the per-incident cap.  `impact_class` is one of
#' policy_breach_only / measured_degradation / confirmed_disruption;
#' `repeat_count` is the number of prior confirmed incidents inside
#' repeat_window_days (0 = first).  A reviewed override wins outright.
cops_credit_deduction_for <- function(severity, override = NULL,
                                      impact_class = NULL,
                                      repeat_count = 0L) {
  cfg <- cops_reputation_cfg()
  cap <- as.integer(cfg$max_points_per_incident)
  if (!is.null(override)) {
    return(max(0L, min(cap,
                       suppressWarnings(as.integer(override)) %||% 0L)))
  }
  sev <- toupper(cops_or_dash(severity, "INFO"))
  base <- cfg$severity_points[[sev]]
  if (is.null(base)) base <- 0L
  imp <- cops_or_dash(impact_class, "policy_breach_only")
  imp_m <- cfg$impact_multiplier[[imp]]
  if (is.null(imp_m)) imp_m <- cfg$impact_multiplier$policy_breach_only
  rc <- suppressWarnings(as.integer(repeat_count)) %||% 0L
  rep_key <- if (rc <= 0L) "first" else if (rc == 1L) "second"
             else "third_or_more"
  rep_m <- cfg$repeat_multiplier[[rep_key]]
  if (is.null(rep_m)) rep_m <- 1.0
  pts <- round(as.numeric(base) * as.numeric(imp_m) * as.numeric(rep_m))
  max(0L, min(cap, as.integer(pts)))
}

#' Count of the user's confirmed incidents inside the repeat window —
#' drives the repeat multiplier at confirm time.
cops_incident_repeat_count <- function(canonical_user_id,
                                       exclude_incident = NULL) {
  cfg <- cops_reputation_cfg()
  # Read-only path: open the store without running schema DDL so a caller
  # racing another writer's IMMEDIATE txn never trips a spurious lock.
  path <- tryCatch(cops_site()$users_db, error = function(e) "")
  if (!nzchar(cops_or_dash(path, "")))
    path <- file.path(tempdir(), "cops-users.sqlite")
  con <- cops_sqlite_open(path)
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  since <- format(Sys.time() - cfg$repeat_window_days * 86400,
                  "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  row <- DBI::dbGetQuery(con, paste0(
    "SELECT COUNT(*) n FROM incidents WHERE canonical_user_id = ? ",
    "AND status IN ('confirmed','upheld') AND confirmed_at >= ? ",
    "AND incident_id != ?"),
    list(canonical_user_id, since,
         cops_or_dash(exclude_incident, "")))
  suppressWarnings(as.integer(row$n[1])) %||% 0L
}

#' Atomically apply a credit transaction.  `points` is the signed delta
#' applied to the stored balance (negative = deduction).  `absolute`
#' instead pins the post-transaction balance — the signed delta stored
#' in the ledger is then computed *inside* the write transaction, so a
#' racing deduction can never make an absolute reset land off-target.
#' Returns the committed ledger row, or a cops_txn_fail sentinel.
cops_credit_apply <- function(canonical_user_id, kind, points,
                              incident_id = NULL, actor = NULL,
                              reason = NULL, ref = NULL,
                              dedupe_key = NULL, reverses_txn = NULL,
                              absolute = NULL) {
  if (!nzchar(cops_or_dash(canonical_user_id, ""))) return(NULL)
  kind <- match.arg(kind, c("initial", "deduct", "adjust", "reset",
                            "reverse", "observe"))
  cops_users_init()
  con <- cops_users_db()
  DBI::dbExecute(con, "BEGIN IMMEDIATE")
  committed <- FALSE
  on.exit({
    if (!committed)
      try(DBI::dbExecute(con, "ROLLBACK"), silent = TRUE)
    DBI::dbDisconnect(con)
  }, add = TRUE)
  row <- DBI::dbGetQuery(con,
    "SELECT reputation_credit FROM users WHERE canonical_user_id = ?",
    list(canonical_user_id))
  if (nrow(row) == 0) {
    return(cops_txn_fail("user_not_found"))
  }
  if (nzchar(cops_or_dash(dedupe_key, ""))) {
    dup <- DBI::dbGetQuery(con,
      "SELECT txn_id FROM credit_ledger WHERE dedupe_key = ?",
      list(dedupe_key))
    if (nrow(dup) > 0) {
      return(cops_txn_fail("duplicate", txn_id = dup$txn_id[1]))
    }
  }
  before <- cops_credit_clamp(row$reputation_credit[1])
  after <- if (!is.null(absolute)) cops_credit_clamp(absolute)
           else cops_credit_clamp(before + as.integer(points))
  applied <- as.integer(after - before)
  txn_id <- cops_users_txn_id("txn")
  now <- cops_users_now()
  pver <- tryCatch(cops_reputation_policy_version(con),
                   error = function(e) NULL)
  DBI::dbExecute(con, paste0(
    "INSERT INTO credit_ledger (txn_id, canonical_user_id, incident_id, ",
    "kind, points, credit_before, credit_after, actor, reason, ref, ",
    "dedupe_key, reverses_txn, policy_version, created_at) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
    list(txn_id, canonical_user_id, cops_users_na(incident_id), kind,
         applied, before, after,
         cops_or_dash(actor, ""), cops_or_dash(reason, ""),
         cops_or_dash(ref, ""), cops_users_na(dedupe_key),
         cops_users_na(reverses_txn), cops_users_na(pver), now))
  DBI::dbExecute(con,
    "UPDATE users SET reputation_credit=?, updated_at=? WHERE canonical_user_id=?",
    list(after, now, canonical_user_id))
  DBI::dbExecute(con, "COMMIT")
  committed <- TRUE
  list(txn_id = txn_id, canonical_user_id = canonical_user_id,
       incident_id = incident_id, kind = kind, points = applied,
       credit_before = before, credit_after = after,
       actor = actor, reason = reason, ref = ref, created_at = now)
}

#' Deduct credit for a confirmed incident.  Idempotent per incident.
#' In `observe_only` mode no balance moves — an `observe` ledger row pins
#' the would-be deduction under the active policy version for backtesting.
cops_credit_deduct_incident <- function(incident, actor = NULL,
                                      override = NULL) {
  rc <- cops_incident_repeat_count(incident$canonical_user_id,
                                   exclude_incident = incident$incident_id)
  deduct <- cops_credit_deduction_for(
    incident$severity, override,
    impact_class = cops_or_dash(incident$impact_class, "policy_breach_only"),
    repeat_count = rc)
  if (identical(cops_reputation_cfg()$mode, "observe_only"))
    return(cops_credit_apply(
      incident$canonical_user_id, "observe", 0L,
      incident_id = incident$incident_id, actor = actor,
      reason = paste0("Confirmed incident ", incident$incident_id,
                      " (observe_only — no deduction applied)"),
      ref = paste0("would_deduct:", -deduct),
      dedupe_key = paste0("deduct|", incident$incident_id)))
  cops_credit_apply(
    incident$canonical_user_id, "deduct", -deduct,
    incident_id = incident$incident_id, actor = actor,
    reason = paste0("Confirmed incident ", incident$incident_id),
    dedupe_key = paste0("deduct|", incident$incident_id))
}

cops_credit_reset <- function(canonical_user_id, target = COPS_CREDIT_MAX,
                              actor = NULL, reason = NULL, ref = NULL) {
  # Absolute target — the delta is resolved inside the write transaction
  # so a racing deduction cannot make the reset land below `target`.
  cops_credit_apply(canonical_user_id, "reset", 0L, absolute = target,
                    actor = actor, reason = reason, ref = ref,
                    dedupe_key = paste0("reset|", canonical_user_id, "|",
                                        format(Sys.time(), "%Y%m%d%H%M%OS6")))
}

#' Reverse a prior deduction (incident overturned).  Original txn stays.
cops_credit_reverse <- function(canonical_user_id, incident_id,
                                actor = NULL, reason = NULL) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  orig <- DBI::dbGetQuery(con, paste0(
    "SELECT txn_id, points FROM credit_ledger WHERE incident_id = ? ",
    "AND kind = 'deduct' ORDER BY created_at DESC LIMIT 1"),
    list(incident_id))
  if (nrow(orig) == 0) return(cops_txn_fail("no_deduction"))
  cops_credit_apply(canonical_user_id, "reverse", -orig$points[1],
                    incident_id = incident_id, actor = actor,
                    reason = reason, reverses_txn = orig$txn_id[1],
                    dedupe_key = paste0("reverse|", incident_id))
}

cops_credit_history <- function(canonical_user_id, limit = 100) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  DBI::dbGetQuery(con, paste0(
    "SELECT * FROM credit_ledger WHERE canonical_user_id = ? ",
    "ORDER BY created_at DESC, txn_id DESC LIMIT ?"),
    list(canonical_user_id, as.integer(limit)))
}
