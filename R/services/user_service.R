# =============================================================================
# services/user_service.R — User accountability service boundary.
# Every op rechecks authorization server-side and returns canonical envelopes.
# =============================================================================

cops_ok <- function(...) list(ok = TRUE, data = list(...), error = NULL)

# api_client.R supplies the real envelope in the app; tests source the
# service standalone.
if (!exists("cops_error", mode = "function")) {
  cops_error <- function(status, message, detail = NULL, data = NULL) {
    list(ok = FALSE, data = data,
         error = list(status = status, message = message, detail = detail))
  }
}

# Services accept either a bare username or a session actor object.
cops_actor_name <- function(actor) {
  if (is.list(actor)) return(cops_or_dash(actor$username, ""))
  cops_or_dash(actor, "")
}

cops_svc_users_list <- function(actor, search = NULL) {
  if (!cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  cops_ok(users = cops_user_list(search = search))
}

#' Lightweight reputation read-out for a set of network ids — used by the
#' workload Overview leaderboards to annotate top consumers with credit
#' standing.
cops_svc_users_reputation <- function(actor, network_ids) {
  if (!cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  ids <- unique(tolower(cops_or_dash(network_ids, character(0))))
  ids <- ids[nzchar(ids)]
  if (!length(ids))
    return(cops_ok(reputation = data.frame(network_id = character(0),
                                           reputation_credit = integer(0),
                                           reputation_category = character(0),
                                           confirmed_violations = integer(0))))
  rows <- unname(cops_users_get_by_network_ids(ids))
  if (!length(rows))
    return(cops_ok(reputation = data.frame(network_id = character(0),
                                           reputation_credit = integer(0),
                                           reputation_category = character(0),
                                           confirmed_violations = integer(0))))
  df <- data.frame(
    network_id = vapply(rows, function(r) cops_or_dash(r$network_id, ""),
                        character(1)),
    reputation_credit = vapply(rows, function(r)
      suppressWarnings(as.integer(r$reputation_credit)), integer(1)),
    confirmed_violations = vapply(rows, function(r)
      suppressWarnings(as.integer(r$confirmed_violations)), integer(1)),
    stringsAsFactors = FALSE)
  df$reputation_category <- vapply(df$reputation_credit,
                                 cops_reputation_category, character(1))
  cops_ok(reputation = df)
}

cops_svc_users_get <- function(actor, canonical_user_id) {
  if (!cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  user$reputation_category <- cops_reputation_category(
    user$reputation_credit)
  activity <- tryCatch({
    con <- cops_workload_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    DBI::dbGetQuery(con, paste0(
      "SELECT node, MAX(last_seen) AS last_seen, COUNT(*) AS samples, ",
      "SUM(processes) AS processes, MAX(cpu_pct) AS max_cpu_pct, ",
      "MAX(rss_bytes) AS max_rss FROM workload_users ",
      "WHERE user = ? GROUP BY node ORDER BY last_seen DESC LIMIT 25"),
      list(user$network_id))
  }, error = function(e) data.frame())
  cops_ok(user = user,
          links = tryCatch(cops_user_identity_links(canonical_user_id),
                           error = function(e) data.frame()),
          incidents = cops_incident_list(canonical_user_id, limit = 50),
          notices = cops_uwarn_notice_history(canonical_user_id, 50),
          credits = cops_credit_history(canonical_user_id, 50),
          activity = activity)
}

cops_svc_users_sync <- function(actor, username, node = NULL,
                                fetch_fn = NULL) {
  if (!cops_is_permitted(actor, "user.profile.manage"))
    return(cops_error("forbidden", "user.profile.manage required"))
  local_ok <- isTRUE(tryCatch(cops_site()$users_local_nss,
                              error = function(e) FALSE))
  if (!nzchar(cops_or_dash(node, "")) && !local_ok)
    return(cops_error("invalid_request",
      "node required — identity resolves via the node agent only"))
  asset <- NULL
  if (nzchar(cops_or_dash(node, ""))) {
    # Resolve the registered asset so the agent route (routes_json/fqdn)
    # and TLS scheme (certificate_serial) come from the registry — a bare
    # hostname reaches no_route before the lookup ever runs.
    for (fld in c("canonical_hostname", "os_hostname", "slurm_hostname",
                  "inventory_name", "fqdn")) {
      hits <- tryCatch(cops_registry_find_asset(fld, node),
                       error = function(e) NULL)
      if (length(hits)) { asset <- hits[[1]]; break }
    }
    if (is.null(asset)) asset <- list(hostname = node, cluster = "")
    asset$hostname <- cops_or_dash(asset$hostname,
      cops_or_dash(asset$canonical_hostname, node))
    asset$cluster <- cops_or_dash(asset$cluster, "")
  }
  res <- cops_user_sync(username, asset = asset, fetch_fn = fetch_fn,
                        actor = cops_actor_name(actor))
  if (!isTRUE(res$ok))
    return(cops_error("not_found",
      paste0("identity lookup failed: ", res$error_code)))
  cops_ok(user = res$user)
}

cops_svc_users_verify_email <- function(actor, canonical_user_id, email,
                                        verified = TRUE) {
  if (!cops_is_permitted(actor, "user.profile.manage"))
    return(cops_error("forbidden", "user.profile.manage required"))
  if (isTRUE(verified) &&
      (!nzchar(cops_or_dash(email, "")) || !cops_email_valid(email)))
    return(cops_error("invalid_request", "valid email required"))
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  cops_user_set_email(canonical_user_id, email, verified,
                      source = "admin")
  tryCatch(cops_audit_log("user.email.verify",
                          actor = cops_actor_name(actor),
                          target = user$network_id,
                          result = if (isTRUE(verified)) "verified"
                          else "unverified"),
           error = function(e) NULL)
  cops_ok(user = cops_user_get(canonical_user_id = canonical_user_id))
}

cops_svc_users_credit_reset <- function(actor, canonical_user_id,
                                        target = 100, reason = NULL,
                                        ref = NULL) {
  if (!cops_is_permitted(actor, "reputation.credit.reset"))
    return(cops_error("forbidden", "reputation.credit.reset required"))
  if (!nzchar(cops_or_dash(reason, "")))
    return(cops_error("invalid_request", "reason is required"))
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  txn <- cops_credit_reset(canonical_user_id, target = target,
                           actor = cops_actor_name(actor),
                           reason = reason, ref = ref)
  if (cops_txn_failed(txn))
    return(cops_error("failed", cops_txn_reason(txn)))
  tryCatch(cops_audit_log("reputation.credit.reset",
                          actor = cops_actor_name(actor),
                          target = user$network_id,
                          result = paste0(txn$credit_before, "->",
                                          txn$credit_after)),
           error = function(e) NULL)
  cops_uwarn_lifecycle_send(user, "user_credit_reset", txn,
                            extra = list(
                              adjustment_type = "Administrative reset",
                              adjustment_reason = reason),
                            actor = cops_actor_name(actor))
  cops_ok(txn = txn,
          user = cops_user_get(canonical_user_id = canonical_user_id))
}

#' Manual credit adjustment — positive or negative delta, ledger kind
#' 'adjust', reason mandatory, balance clamped to [0,100].
cops_svc_users_credit_adjust <- function(actor, canonical_user_id,
                                         delta, reason = NULL, ref = NULL) {
  if (!cops_is_permitted(actor, "reputation.credit.reset"))
    return(cops_error("forbidden", "reputation.credit.reset required"))
  if (!nzchar(cops_or_dash(reason, "")))
    return(cops_error("invalid_request", "reason is required"))
  delta <- suppressWarnings(as.integer(delta))
  if (is.na(delta) || delta == 0L)
    return(cops_error("invalid_request", "non-zero credit delta required"))
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  txn <- cops_credit_apply(canonical_user_id, "adjust", delta,
                           actor = cops_actor_name(actor),
                           reason = reason, ref = ref,
                           dedupe_key = paste0(
                             "adjust|", canonical_user_id, "|",
                             format(Sys.time(), "%Y%m%d%H%M%OS6")))
  if (cops_txn_failed(txn))
    return(cops_error("failed", cops_txn_reason(txn)))
  tryCatch(cops_audit_log("reputation.credit.adjust",
                          actor = cops_actor_name(actor),
                          target = user$network_id,
                          result = sprintf("%+d: %d->%d", txn$points,
                                           txn$credit_before,
                                           txn$credit_after)),
           error = function(e) NULL)
  cops_uwarn_lifecycle_send(user, "user_credit_adjustment", txn,
                            extra = list(
                              adjustment_type = "Manual adjustment",
                              adjustment_reason = reason),
                            actor = cops_actor_name(actor))
  cops_ok(txn = txn,
          user = cops_user_get(canonical_user_id = canonical_user_id))
}

cops_svc_incidents_list <- function(actor, canonical_user_id = NULL,
                                    status = NULL) {
  if (!cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  cops_ok(incidents = cops_incident_list(canonical_user_id, status))
}

#' Register a workload finding as a reviewable accountability incident.
cops_svc_incidents_from_finding <- function(actor, finding_id) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  finding <- tryCatch({
    con <- cops_workload_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    row <- DBI::dbGetQuery(con,
      "SELECT * FROM workload_findings WHERE finding_id = ?",
      list(finding_id))
    if (nrow(row)) as.list(row[1, , drop = FALSE]) else NULL
  }, error = function(e) NULL)
  if (is.null(finding)) return(cops_error("not_found", "finding not found"))
  if (isTRUE(as.integer(finding$dry_run)) || identical(
      cops_or_dash(finding$state, ""), "suppressed"))
    return(cops_error("invalid_request",
                      "suppressed/dry-run findings cannot become incidents"))
  uname <- cops_or_dash(finding$user, "")
  if (!nzchar(uname))
    return(cops_error("invalid_request", "finding has no attributed user"))
  user <- cops_user_get(network_id = uname)
  if (is.null(user)) {
    # Resolve on demand through the protected node's agent — the only
    # sanctioned LDAP/SSSD read path.
    sync <- cops_user_sync(uname,
      asset = list(hostname = cops_or_dash(finding$node, ""), cluster = ""),
      actor = cops_actor_name(actor))
    if (isTRUE(sync$ok)) user <- cops_user_get(network_id = uname)
  }
  if (is.null(user))
    return(cops_error("not_found",
                      "user not in registry; node agent lookup failed"))
  inc <- cops_incident_from_finding(finding, user$canonical_user_id)
  # Notice templates in automatic mode skip the manual confirm step —
  # the incident confirms as "system" and dispatches immediately.
  if (!is.null(inc) && identical(cops_or_dash(inc$status, ""), "pending")) {
    inc <- tryCatch(cops_uwarn_auto_confirm(inc), error = function(e) inc)
  }
  cops_ok(incident = inc)
}

#' Confirm a pending incident: apply the credit deduction atomically, then
#' run the automatic-notification rule for the mapped template.
cops_svc_incident_confirm <- function(actor, incident_id,
                                      deduction = NULL,
                                      impact_class = NULL) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  if (!inc$status %in% c("pending", "under_review"))
    return(cops_error("invalid_request",
                      paste0("incident is ", inc$status,
                             " — not open for review")))
  imp <- cops_or_dash(impact_class,
                      cops_or_dash(inc$impact_class, "policy_breach_only"))
  if (!imp %in% c("policy_breach_only", "measured_degradation",
                  "confirmed_disruption"))
    return(cops_error("invalid_request", paste0(
      "impact_class must be policy_breach_only, measured_degradation, ",
      "or confirmed_disruption")))
  inc$impact_class <- imp
  txn <- cops_credit_deduct_incident(inc, actor = cops_actor_name(actor),
                                     override = deduction)
  if (cops_txn_failed(txn) &&
      !identical(cops_txn_reason(txn), "duplicate"))
    return(cops_error("failed", cops_txn_reason(txn)))
  # Atomic pending→confirmed claim: a racing confirm that already
  # transitioned the row makes this one fail instead of double-counting.
  claimed <- cops_user_incident_transition(incident_id,
    c("pending", "under_review"), "confirmed",
    list(confirmed_by = cops_actor_name(actor),
         confirmed_at = cops_users_now(), impact_class = imp,
         credit_txn_id = if (!is.null(txn)) txn$txn_id else inc$credit_txn_id))
  if (!isTRUE(claimed))
    return(cops_error("invalid_request",
                      "incident is no longer pending"))
  cops_users_init()
  con <- cops_users_db(); on.exit(DBI::dbDisconnect(con), add = TRUE)
  DBI::dbExecute(con, paste0(
    "UPDATE users SET confirmed_violations = confirmed_violations + 1, ",
    "updated_at = ? WHERE canonical_user_id = ?"),
    list(cops_users_now(), inc$canonical_user_id))
  tryCatch(cops_audit_log("reputation.incident.confirm",
                          actor = cops_actor_name(actor),
                          target = incident_id,
                          result = paste0("deduct:",
                                          if (!is.null(txn)) -txn$points
                                          else 0)),
           error = function(e) NULL)
  updated <- cops_incident_get(incident_id)
  dispatch <- cops_uwarn_dispatch_incident(
    updated, txn = txn, actor = cops_actor_name(actor))
  cops_ok(incident = updated, txn = txn, dispatch = dispatch)
}

cops_svc_incident_overturn <- function(actor, incident_id, reason) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  if (!nzchar(cops_or_dash(reason, "")))
    return(cops_error("invalid_request", "review reason is required"))
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  if (!inc$status %in% c("confirmed", "appealed", "upheld"))
    return(cops_error("invalid_request",
                      "only incidents holding a deduction overturn"))
  txn <- cops_credit_reverse(inc$canonical_user_id, incident_id,
                             actor = cops_actor_name(actor),
                             reason = reason)
  if (cops_txn_failed(txn) &&
      !identical(cops_txn_reason(txn), "duplicate"))
    return(cops_error("failed", cops_txn_reason(txn)))
  # Atomic claim so a racing overturn cannot double-restore
  # (the reverse|incident_id dedupe key backstops this).
  claimed <- cops_user_incident_transition(
    incident_id, c("confirmed", "appealed", "upheld"), "overturned",
    list(review_reason = reason))
  if (!isTRUE(claimed))
    return(cops_error("invalid_request",
                      "incident is no longer confirmed"))
  tryCatch(cops_audit_log("reputation.incident.overturn",
                          actor = cops_actor_name(actor),
                          target = incident_id,
                          result = paste0("restore:",
                                          if (!is.null(txn)) txn$points
                                          else 0)),
           error = function(e) NULL)
  user <- cops_user_get(canonical_user_id = inc$canonical_user_id)
  cops_uwarn_lifecycle_send(user, "user_violation_overturned", txn,
                            incident = inc,
                            extra = list(review_reason = reason,
                                         credits_restored =
                                           if (!is.null(txn)) txn$points
                                           else 0),
                            actor = cops_actor_name(actor))
  cops_ok(incident = cops_incident_get(incident_id), txn = txn)
}

cops_svc_incident_resolve <- function(actor, incident_id, summary = NULL) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  claimed <- cops_user_incident_transition(
    incident_id, c("pending", "confirmed"), "resolved",
    list(resolved_at = cops_users_now(), review_reason = summary))
  if (!isTRUE(claimed))
    return(cops_error("invalid_request",
                      paste0("incident is ", inc$status,
                             " — already finalized")))
  user <- cops_user_get(canonical_user_id = inc$canonical_user_id)
  cops_uwarn_lifecycle_send(user, "user_violation_resolved", NULL,
                            incident = cops_incident_get(incident_id),
                            extra = list(
                              resolved_at = cops_users_now(),
                              resolution_summary =
                                cops_or_dash(summary, "Resolved.")),
                            actor = cops_actor_name(actor))
  cops_ok(incident = cops_incident_get(incident_id))
}

# --- Extended incident lifecycle -------------------------------------------
# detected(pending) → under_review → confirmed | dismissed
# confirmed → appealed → upheld | overturned ; non-pending → closed

cops_svc_incident_mark_review <- function(actor, incident_id) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  if (!cops_user_incident_transition(incident_id, "pending", "under_review"))
    return(cops_error("invalid_request",
                      paste0("incident is ", inc$status,
                             " — not pending")))
  cops_ok(incident = cops_incident_get(incident_id))
}

#' Dismiss a finding-turned-incident (false positive / not a violation).
cops_svc_incident_dismiss <- function(actor, incident_id, reason) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  if (!nzchar(cops_or_dash(reason, "")))
    return(cops_error("invalid_request", "dismiss reason is required"))
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  if (!cops_user_incident_transition(incident_id, c("pending", "under_review"),
                                "dismissed",
                                list(dismissed_reason = reason)))
    return(cops_error("invalid_request",
                      paste0("incident is ", inc$status,
                             " — not open for dismissal")))
  tryCatch(cops_audit_log("reputation.incident.dismiss",
                          actor = cops_actor_name(actor),
                          target = incident_id, result = reason),
           error = function(e) NULL)
  cops_ok(incident = cops_incident_get(incident_id))
}

#' Appeal a confirmed incident — the affected user (self-service) or staff.
cops_svc_incident_appeal <- function(actor, incident_id, reason) {
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  owner <- cops_user_get(canonical_user_id = inc$canonical_user_id)
  is_owner <- !is.null(owner) &&
    identical(tolower(cops_or_dash(owner$network_id, "")),
              tolower(cops_actor_name(actor)))
  if (!is_owner &&
      !cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden",
                      "only the affected user or a reviewer may appeal"))
  if (!nzchar(cops_or_dash(reason, "")))
    return(cops_error("invalid_request", "appeal reason is required"))
  if (!cops_user_incident_transition(incident_id, "confirmed", "appealed",
      list(appeal_reason = reason, appealed_at = cops_users_now())))
    return(cops_error("invalid_request",
                      paste0("incident is ", inc$status,
                             " — only confirmed incidents appeal")))
  tryCatch(cops_audit_log("reputation.incident.appeal",
                          actor = cops_actor_name(actor),
                          target = incident_id, result = reason),
           error = function(e) NULL)
  cops_ok(incident = cops_incident_get(incident_id))
}

#' Uphold an appealed incident — deduction stands, lifecycle continues.
cops_svc_incident_uphold <- function(actor, incident_id, reason = NULL) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  if (!cops_user_incident_transition(incident_id, "appealed", "upheld",
                                list(review_reason = reason)))
    return(cops_error("invalid_request",
                      paste0("incident is ", inc$status,
                             " — only appealed incidents uphold")))
  tryCatch(cops_audit_log("reputation.incident.uphold",
                          actor = cops_actor_name(actor),
                          target = incident_id,
                          result = cops_or_dash(reason, "upheld")),
           error = function(e) NULL)
  cops_ok(incident = cops_incident_get(incident_id))
}

#' Close any finalized incident — terminal bookkeeping state.
cops_svc_incident_close <- function(actor, incident_id, note = NULL) {
  if (!cops_is_permitted(actor, "reputation.incident.review"))
    return(cops_error("forbidden", "reputation.incident.review required"))
  inc <- cops_incident_get(incident_id)
  if (is.null(inc)) return(cops_error("not_found", "incident not found"))
  if (!cops_user_incident_transition(
      incident_id, c("under_review", "confirmed", "dismissed", "appealed",
                     "upheld", "overturned", "resolved"), "closed",
      list(closed_at = cops_users_now(),
           review_reason = cops_or_dash(note, inc$review_reason))))
    return(cops_error("invalid_request",
                      paste0("incident is ", inc$status,
                             " — cannot close a pending incident")))
  tryCatch(cops_audit_log("reputation.incident.close",
                          actor = cops_actor_name(actor),
                          target = incident_id,
                          result = cops_or_dash(note, "closed")),
           error = function(e) NULL)
  cops_ok(incident = cops_incident_get(incident_id))
}

cops_svc_warn_templates <- function(actor) {
  if (!cops_is_permitted(actor, "user.warning.view"))
    return(cops_error("forbidden", "user.warning.view required"))
  cops_ok(templates = cops_user_warning_template_list())
}

cops_svc_warn_template_save <- function(actor, template_id, fields) {
  if (!cops_is_permitted(actor, "user.warning.templates.manage"))
    return(cops_error("forbidden", "user.warning.templates.manage required"))
  if ("auto_mode" %in% names(fields) &&
      !cops_is_permitted(actor, "user.warning.auto.manage"))
    return(cops_error("forbidden", "user.warning.auto.manage required"))
  tpl <- cops_user_warning_template_save(template_id, fields,
                                         cops_actor_name(actor))
  if (is.null(tpl)) return(cops_error("not_found", "template not found"))
  tryCatch(cops_audit_log("user.warning.template.save",
                          actor = cops_actor_name(actor),
                          target = template_id,
                          result = paste0("v", tpl$version)),
           error = function(e) NULL)
  cops_ok(template = tpl)
}

cops_svc_warn_preview <- function(actor, canonical_user_id, template_id,
                                  incident_id = NULL) {
  if (!cops_is_permitted(actor, "user.warning.view"))
    return(cops_error("forbidden", "user.warning.view required"))
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  inc <- if (nzchar(cops_or_dash(incident_id, "")))
    cops_incident_get(incident_id) else NULL
  txn <- cops_uwarn_txn_for(inc)
  prev <- cops_user_warning_preview(user, template_id, inc, txn)
  tpl <- cops_user_warning_template_get(template_id)
  if (!is.null(tpl) && as.integer(tpl$default_deduction) > 0L &&
      (is.null(inc) || !identical(inc$status, "confirmed"))) {
    prev$sendable <- FALSE
    prev$gate_reason <- paste0(
      "deduction-bearing notices require a confirmed incident",
      if (!is.null(inc)) paste0(" (", inc$incident_id, " is ",
                                inc$status, ")") else "")
  }
  if (!isTRUE(prev$ok)) return(cops_error("failed", prev$reason))
  tryCatch(cops_audit_log("user.warning.preview",
                          actor = cops_actor_name(actor),
                          target = user$network_id,
                          result = paste0("preview:", template_id)),
           error = function(e) NULL)
  cops_ok(preview = prev[c("rendered", "recipient", "recipient_verified",
                           "sendable", "gate_reason")])
}

#' Manual send: never mutates credit — the email renders the committed
#' ledger txn for confirmed incidents, current balance otherwise.
cops_svc_warn_send <- function(actor, canonical_user_id, template_id,
                               incident_id = NULL, note = NULL) {
  if (!cops_is_permitted(actor, "user.warning.send"))
    return(cops_error("forbidden", "user.warning.send required"))
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  tpl <- cops_user_warning_template_get(template_id)
  if (is.null(tpl)) return(cops_error("not_found", "template not found"))
  if (!isTRUE(as.integer(tpl$manual_enabled) == 1L))
    return(cops_error("invalid_request",
                      "manual send disabled for this template"))
  inc <- if (nzchar(cops_or_dash(incident_id, "")))
    cops_incident_get(incident_id) else NULL
  if (as.integer(tpl$default_deduction) > 0L) {
    if (is.null(inc) || !identical(inc$status, "confirmed"))
      return(cops_error("invalid_request",
                        "deduction-bearing notices require a confirmed incident"))
  }
  txn <- cops_uwarn_txn_for(inc)
  gate <- cops_uwarn_gate(user, origin = "manual")
  if (!isTRUE(gate$ok))
    return(cops_error("suppressed", paste0("send gate: ", gate$reason)))
  data <- cops_user_warning_data(user, inc, txn, tpl,
                                 extra = list(note = cops_or_dash(note, "")))
  out <- cops_user_warning_queue(user, tpl, data, origin = "manual",
                                 actor = cops_actor_name(actor),
                                 incident_id = inc$incident_id %||% NULL,
                                 credit_txn_id = txn$txn_id %||% NULL,
                                 note = note)
  if (!isTRUE(out$ok))
    return(cops_error("suppressed", cops_or_dash(out$suppressed, "failed")))
  cops_ok(notice_id = out$notice_id, message_id = out$message_id,
          subject = out$subject)
}

#' Administrator resend — new resend id, mandatory reason, audit trail.
cops_svc_warn_resend <- function(actor, notice_id, reason) {
  if (!cops_is_permitted(actor, "user.warning.send"))
    return(cops_error("forbidden", "user.warning.send required"))
  if (!nzchar(cops_or_dash(reason, "")))
    return(cops_error("invalid_request", "resend reason is required"))
  cops_users_init()
  con <- cops_users_db(); on.exit(DBI::dbDisconnect(con), add = TRUE)
  orig <- DBI::dbGetQuery(con,
    "SELECT * FROM user_notice_log WHERE notice_id = ?", list(notice_id))
  if (nrow(orig) == 0) return(cops_error("not_found", "notice not found"))
  orig <- as.list(orig[1, , drop = FALSE])
  user <- cops_user_get(canonical_user_id = orig$canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  tpl <- cops_user_warning_template_get(orig$template_id)
  if (is.null(tpl)) return(cops_error("not_found", "template not found"))
  inc <- if (nzchar(cops_or_dash(orig$incident_id, "")))
    cops_incident_get(orig$incident_id) else NULL
  txn <- cops_uwarn_txn_for(inc)
  gate <- cops_uwarn_gate(user, origin = "manual", bypass_cooldown = TRUE)
  if (!isTRUE(gate$ok))
    return(cops_error("suppressed", paste0("send gate: ", gate$reason)))
  resend_id <- cops_users_txn_id("rs")
  data <- cops_user_warning_data(user, inc, txn, tpl)
  out <- cops_user_warning_queue(user, tpl, data, origin = "manual",
                                 actor = cops_actor_name(actor),
                                 incident_id = orig$incident_id,
                                 credit_txn_id = orig$credit_txn_id,
                                 resend_of = notice_id,
                                 resend_id = resend_id, reason = reason)
  if (!isTRUE(out$ok))
    return(cops_error("suppressed", cops_or_dash(out$suppressed, "failed")))
  tryCatch(cops_audit_log("user.warning.resend",
                          actor = cops_actor_name(actor),
                          target = user$network_id,
                          result = notice_id, reason = reason),
           error = function(e) NULL)
  cops_ok(notice_id = out$notice_id, message_id = out$message_id)
}

cops_svc_warn_deliveries <- function(actor, canonical_user_id = NULL) {
  if (!cops_is_permitted(actor, "user.warning.history.view"))
    return(cops_error("forbidden", "user.warning.history.view required"))
  notices <- cops_uwarn_notice_history(canonical_user_id, 200)
  if (nrow(notices)) {
    statuses <- tryCatch({
      con <- cops_notify_db()
      on.exit(DBI::dbDisconnect(con), add = TRUE)
      ids <- notices$message_id[!is.na(notices$message_id)]
      if (!length(ids)) return(NULL)
      qs <- paste(rep("?", length(ids)), collapse = ",")
      DBI::dbGetQuery(con, paste0(
        "SELECT message_id, status, attempt_count, error_summary, sent_at ",
        "FROM outbox WHERE message_id IN (", qs, ")"),
        as.list(ids))
    }, error = function(e) NULL)
    if (!is.null(statuses) && nrow(statuses)) {
      idx <- match(notices$message_id, statuses$message_id)
      notices$delivery_status <- statuses$status[idx]
      notices$delivery_attempts <- statuses$attempt_count[idx]
      notices$delivery_error <- statuses$error_summary[idx]
      notices$delivery_sent_at <- statuses$sent_at[idx]
    }
  }
  cops_ok(deliveries = notices)
}

#' Ledger txn that an incident's deduction committed (NULL otherwise).
cops_uwarn_txn_for <- function(incident) {
  if (is.null(incident) || !nzchar(cops_or_dash(incident$credit_txn_id, "")))
    return(NULL)
  cops_users_init()
  con <- cops_users_db(); on.exit(DBI::dbDisconnect(con), add = TRUE)
  row <- DBI::dbGetQuery(con,
    "SELECT * FROM credit_ledger WHERE txn_id = ?",
    list(incident$credit_txn_id))
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}

#' Lifecycle notices (reset / adjust / overturn / resolve) — automatic per
#' catalog rule; recipient gates apply; failures never roll the txn back.
cops_uwarn_lifecycle_send <- function(user, template_id, txn,
                                      incident = NULL, extra = list(),
                                      actor = "system") {
  tryCatch({
    cfg <- cops_uwarn_cfg()
    if (!isTRUE(cfg$enabled)) return(invisible(FALSE))
    tpl <- cops_user_warning_template_get(template_id)
    if (is.null(tpl) || tpl$auto_mode != "automatic")
      return(invisible(FALSE))
    gate <- cops_uwarn_gate(user, origin = "automatic")
    if (!isTRUE(gate$ok)) {
      cops_uwarn_log_suppressed(user, tpl, incident, txn, gate$reason)
      return(invisible(FALSE))
    }
    data <- cops_user_warning_data(user, incident, txn, tpl, extra)
    cops_user_warning_queue(user, tpl, data, origin = "automatic",
                            actor = actor,
                            incident_id = incident$incident_id %||% NULL,
                            credit_txn_id = if (!is.null(txn)) txn$txn_id
                                            else NULL,
                            trigger = "lifecycle")
  }, error = function(e) invisible(FALSE))
  invisible(TRUE)
}

#' Focus a profile by network id: registry first, then a single read-only
#' agent lookup against `node` (the protected node's LDAP/SSSD path).
#' Returns the canonical user id for the UI to select.
cops_svc_users_focus <- function(actor, network_id, node = NULL) {
  if (!cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  uname <- trimws(cops_or_dash(network_id, ""))
  if (!nzchar(uname) || !grepl("^[a-zA-Z0-9._-]{1,64}\\$?$", uname))
    return(cops_error("invalid_request", "invalid network id"))
  user <- cops_user_get(network_id = uname)
  if (is.null(user)) {
    if (!nzchar(cops_or_dash(node, "")))
      return(cops_error("not_found",
                        "identity not synced; the owning node is unknown"))
    # Resolve the registered asset so agent routes (routes_json/fqdn) and
    # TLS scheme (certificate_serial) come from the registry — a bare
    # hostname stub reaches no_route before the lookup ever runs.
    asset <- NULL
    for (fld in c("canonical_hostname", "os_hostname", "slurm_hostname",
                  "inventory_name", "fqdn")) {
      hits <- tryCatch(cops_registry_find_asset(fld, node),
                       error = function(e) NULL)
      if (length(hits)) { asset <- hits[[1]]; break }
    }
    if (is.null(asset)) asset <- list(hostname = node, cluster = "")
    asset$hostname <- cops_or_dash(asset$hostname,
      cops_or_dash(asset$canonical_hostname, node))
    asset$cluster <- cops_or_dash(asset$cluster, "")
    sync <- cops_user_sync(uname, asset = asset,
      actor = cops_actor_name(actor))
    if (isTRUE(sync$ok)) user <- cops_user_get(network_id = uname)
  }
  if (is.null(user))
    return(cops_error("not_found", "identity lookup failed on node agent"))
  cops_ok(canonical_user_id = user$canonical_user_id,
          network_id = user$network_id)
}

# --- Phase 6/7: reputation reads, activity, review router ------------------

cops_svc_user_activity <- function(actor, canonical_user_id) {
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  is_owner <- identical(tolower(cops_or_dash(user$network_id, "")),
                        tolower(cops_actor_name(actor)))
  if (!is_owner && !cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  cops_ok(activity = cops_user_activity(canonical_user_id))
}

cops_svc_user_reputation <- function(actor, canonical_user_id) {
  user <- cops_user_get(canonical_user_id = canonical_user_id)
  if (is.null(user)) return(cops_error("not_found", "user not found"))
  is_owner <- identical(tolower(cops_or_dash(user$network_id, "")),
                        tolower(cops_actor_name(actor)))
  if (!is_owner && !cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  cops_ok(reputation = cops_user_reputation(canonical_user_id))
}

cops_svc_reputation_groups <- function(actor) {
  if (!cops_is_permitted(actor, "reputation.groups.view"))
    return(cops_error("forbidden", "reputation.groups.view required"))
  cops_ok(groups = cops_reputation_groups(),
          min_members = COPS_GROUP_MIN_MEMBERS)
}

cops_svc_reputation_policies <- function(actor) {
  if (!cops_is_permitted(actor, "user.profile.view"))
    return(cops_error("forbidden", "user.profile.view required"))
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  cops_ok(active = cops_reputation_cfg(),
          active_version = cops_reputation_policy_version(),
          versions = DBI::dbGetQuery(con,
            "SELECT version, active, created_at FROM reputation_policies
             ORDER BY created_at DESC"))
}

#' Combined review action — the spec's POST .../review surface.
cops_svc_incident_review <- function(actor, incident_id, action,
                                     reason = NULL, deduction = NULL,
                                     impact_class = NULL) {
  switch(tolower(cops_or_dash(action, "")),
    review   = cops_svc_incident_mark_review(actor, incident_id),
    confirm  = cops_svc_incident_confirm(actor, incident_id, deduction,
                                         impact_class),
    dismiss  = cops_svc_incident_dismiss(actor, incident_id, reason),
    uphold   = cops_svc_incident_uphold(actor, incident_id, reason),
    overturn = cops_svc_incident_overturn(actor, incident_id, reason),
    resolve  = cops_svc_incident_resolve(actor, incident_id, reason),
    close    = cops_svc_incident_close(actor, incident_id, reason),
    cops_error("invalid_request", paste0(
      "action must be review, confirm, dismiss, uphold, overturn, ",
      "resolve, or close")))
}
