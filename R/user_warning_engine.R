# =============================================================================
# user_warning_engine.R — Preview, queue, and automatic dispatch of user
# warning emails through the existing notification outbox.
#
# Score-bearing notices render the committed credit-ledger snapshot — the
# email NEVER recomputes a balance.  Delivery stays in the shared outbox;
# user_notice_log persists the user/incident/txn linkage for audit.
# =============================================================================

# Feature is on by default so manual Send Email works; every template's
# auto_mode is "manual" until an operator opts a rule into automatic.
cops_uwarn_defaults <- list(
  enabled = TRUE,
  default_mode = "manual",
  cooldown_hours = 24L,
  max_per_user_per_day = 2L,
  require_verified_recipient = TRUE,
  deduplicate_by_incident = TRUE,
  cc_recipients = list(),
  email_fallback_domain = "",
  base_url_path = "#workloads")

cops_uwarn_cfg <- function() {
  # Refresh on mtime so yml saves (and sibling-process writes) apply without
  # a restart — same cheap stat() pattern other config readers use.
  if (exists("cops_notify_config_refresh", mode = "function"))
    tryCatch(cops_notify_config_refresh(), error = function(e) NULL)
  cfg <- cops_uwarn_defaults
  live <- tryCatch(COPS_NOTIFICATION_CFG$user_warning_email,
                   error = function(e) NULL)
  if (is.list(live)) {
    for (k in intersect(names(live), names(cfg))) {
      if (!is.null(live[[k]])) cfg[[k]] <- live[[k]]
    }
  }
  cfg$enabled <- isTRUE(cfg$enabled)
  cfg$cooldown_hours <- suppressWarnings(as.integer(cfg$cooldown_hours))
  if (is.na(cfg$cooldown_hours)) cfg$cooldown_hours <- 24L
  cfg$max_per_user_per_day <- suppressWarnings(
    as.integer(cfg$max_per_user_per_day))
  if (is.na(cfg$max_per_user_per_day)) cfg$max_per_user_per_day <- 2L
  cfg$cc_recipients <- unique(trimws(as.character(
    unlist(cfg$cc_recipients, use.names = FALSE))))
  cfg$cc_recipients <- cfg$cc_recipients[
    nzchar(cfg$cc_recipients) &
      vapply(cfg$cc_recipients, cops_email_valid, logical(1))]
  cfg$email_fallback_domain <- tolower(trimws(
    cops_or_dash(cfg$email_fallback_domain, "")))
  cfg
}

#' Resolve the deliverable address: the stored (LDAP-enriched) email wins;
#' when it is missing or invalid and email_fallback_domain is configured,
#' synthesize <network_id>@<domain>.  The synthesized address is the
#' deployment's canonical mailbox — it satisfies require_verified_recipient
#' by construction but never marks the stored record verified.
cops_uwarn_resolve_email <- function(user, cfg = cops_uwarn_cfg()) {
  email <- trimws(cops_or_dash(user$email, ""))
  if (nzchar(email) && cops_email_valid(email))
    return(list(email = email, fallback = FALSE))
  dom <- cfg$email_fallback_domain
  nid <- trimws(cops_or_dash(user$network_id, ""))
  if (nzchar(dom) && grepl("^[A-Za-z0-9._%+-]+$", nid)) {
    cand <- paste0(nid, "@", dom)
    if (cops_email_valid(cand)) return(list(email = cand, fallback = TRUE))
  }
  list(email = "", fallback = FALSE)
}

#' Authenticated review links — built from the configured public FND like
#' the branded mail wrapper; fragment URLs stay sub-path/proxy safe and
#' still require a COPS session to open.
cops_uwarn_app_url <- function(fragment) {
  base <- tryCatch(cops_public_url(), error = function(e) "")
  paste0(base, fragment)
}

#' Directory names arrive as raw LDAP cn/displayName values such as
#' "Abouzaid;Mostafa" or "Abouzaid, Mostafa" — normalize to "Mostafa
#' Abouzaid" for greetings.  Values already in given-first order pass
#' through unchanged.
cops_uwarn_friendly_name <- function(display_name, fallback = "there") {
  nm <- cops_or_dash(display_name, "")
  # NSS placeholder GECOS ("LDAP User", "<uid> LDAP User") is not a
  # name — strip the boilerplate; whatever remains, else the fallback.
  if (exists("cops_user_strip_placeholder_name", mode = "function"))
    nm <- cops_user_strip_placeholder_name(nm)
  if (!nzchar(nm)) return(cops_or_dash(fallback, "there"))
  if (grepl(";", nm, fixed = TRUE)) {
    parts <- trimws(strsplit(nm, ";", fixed = TRUE)[[1]])
    nm <- paste(c(parts[-1], parts[1]), collapse = " ")
  } else if (grepl(",", nm, fixed = TRUE)) {
    parts <- trimws(strsplit(nm, ",", fixed = TRUE)[[1]])
    nm <- paste(c(parts[-1], parts[1]), collapse = " ")
  }
  cops_or_dash(trimws(nm), fallback)
}

#' Resolve an incident's cluster label: stored value → identity/prefix
#' map → configured head-node match → DNS login-tier names.  Login-tier
#' nodes serve every cluster and are not members of one — say so plainly.
cops_uwarn_cluster <- function(cluster, node = NULL, slurm_cluster = "") {
  cl <- cops_or_dash(cluster, "")
  if (nzchar(cl)) return(cl)
  if (exists("cops_node_cluster", mode = "function")) {
    cl <- tryCatch(cops_or_dash(cops_node_cluster(node), ""),
                   error = function(e) "")
    if (nzchar(cl)) return(cl)
  }
  # The node's own slurm client config names the cluster it actually
  # submits to — the authoritative login-node -> cluster binding
  # (hpc5/6/7 report "smaster2", i.e. Pioneer).
  sc <- tolower(cops_or_dash(slurm_cluster, ""))
  base <- tolower(sub("\\..*$", "", cops_or_dash(node, "")))
  if (exists("cops_load_clusters", mode = "function")) {
    cls <- tryCatch(cops_load_clusters()$clusters, error = function(e) list())
    if (nzchar(sc)) {
      for (c in cls %||% list()) {
        if (identical(tolower(as.character(c$name %||% "")), sc))
          return(cops_or_dash(c$public_name, sc))
      }
      return(sc)   # a real slurm name even when unmapped
    }
    if (nzchar(base)) {
      for (c in cls %||% list()) {
        if (identical(tolower(as.character(c$head_node %||% "")), base))
          return(cops_or_dash(c$public_name, cops_or_dash(c$name, base)))
      }
    }
  } else if (nzchar(sc)) {
    return(sc)
  }
  if (grepl("^(hpc|hpcc|login)", base)) return("the shared HPC login tier")
  "the shared login nodes (not a compute cluster)"
}

#' Fill missing directory fields from LDAP when the stored profile has
#' gaps (e.g. a sync ran while the directory was unreachable).  Read-only
#' enrichment: only empty fields are filled, existing values are never
#' overwritten, and the fill is persisted so later renders reuse it.
cops_uwarn_ldap_fill <- function(user, node = NULL) {
  # A placeholder-or-username display_name ("mxa1026 LDAP User", bare
  # "LDAP User") counts as a gap — NSS boilerplate and uid echoes are
  # missing data, not a name worth keeping.  The stripper lives in
  # user_identity.R; degrade to empty-only checks when it is unsourced.
  has_strip <- exists("cops_user_strip_placeholder_name", mode = "function")
  name_missing <- has_strip && {
    stripped <- cops_user_strip_placeholder_name(user$display_name)
    !nzchar(stripped) ||
      identical(tolower(stripped),
                tolower(cops_or_dash(user$network_id, "")))
  }
  need <- name_missing ||
    any(vapply(c("display_name", "email", "title", "department"),
               function(f) !nzchar(cops_or_dash(user[[f]], "")),
               logical(1)))
  if (!need) return(user)
  dcfg <- tryCatch(cops_directory_cfg(), error = function(e) NULL)
  if (is.null(dcfg) || !isTRUE(dcfg$enabled)) return(user)
  rec <- tryCatch(
    cops_directory_lookup(cops_or_dash(user$network_id, ""),
                          node = node),
    error = function(e) NULL)
  if (is.null(rec) || cops_lookup_failed(rec)) return(user)
  for (f in c("display_name", "email", "title", "department", "ldap_dn")) {
    cur <- cops_or_dash(user[[f]], "")
    gap <- !nzchar(cur) ||
      (has_strip && identical(f, "display_name") && {
        s <- cops_user_strip_placeholder_name(cur)
        !nzchar(s) ||
          identical(tolower(s),
                    tolower(cops_or_dash(user$network_id, "")))
      })
    if (gap && nzchar(cops_or_dash(rec[[f]], ""))) user[[f]] <- rec[[f]]
  }
  tryCatch({
    if (exists("cops_user_upsert", mode = "function")) {
      rec$enrich_only <- TRUE
      cops_user_upsert(rec)
    }
  }, error = function(e) NULL)
  user
}

#' Canonical template-data contract (Phase 7).  `txn` is the committed
#' credit_ledger row for score-bearing notices; NULL for zero-deduction
#' notices renders the current authoritative balance.
#' Live Slurm view for a notice — real partition names and the user's
#' accounting associations pulled from the incident node's agent.
#' Every field degrades to honest "not recorded" text when the node has
#' no slurm client or the accounting endpoint is unavailable.
cops_uwarn_slurm_info <- function(node, username) {
  out <- list(partition_list = "no partition data from this node",
              partition_guide = "",
              cluster_name = "")
  if (!nzchar(cops_or_dash(node, ""))) return(out)
  asset <- tryCatch({
    a <- NULL
    for (fld in c("canonical_hostname", "os_hostname", "slurm_hostname",
                  "inventory_name", "fqdn")) {
      hits <- tryCatch(cops_registry_find_asset(fld, node),
                       error = function(e) NULL)
      if (length(hits)) { a <- hits[[1]]; break }
    }
    a %||% list(hostname = node)
  }, error = function(e) list(hostname = node))
  cn <- tryCatch(
    cops_user_agent_get(asset, "/api/v1/slurm/cluster_name",
                      timeout = 8L), error = function(e) NULL)
  out$cluster_name <- cops_or_dash(tryCatch(
    cn$payload$data$cluster_name %||% cn$payload$cluster_name %||%
      cn$payload$data$name %||% cn$payload$name,
    error = function(e) NULL), "")
  pr <- tryCatch(
    cops_user_agent_get(asset, "/api/v1/slurm/partitions",
                      timeout = 8L), error = function(e) NULL)
  ps <- tryCatch(pr$payload$data$partitions %||% pr$payload$partitions,
                 error = function(e) NULL)
  if (length(ps)) {
    names <- unique(vapply(ps, function(p)
      cops_or_dash(p$partition, ""), character(1)))
    names <- names[nzchar(names)]
    # Cluster-internal partitions are real but irrelevant to the user.
    visible <- setdiff(names, c("management"))
    if (length(visible))
      out$partition_list <- paste(visible, collapse = ", ")
    grp <- function(pat) sort(visible[grepl(pat, visible,
                                            ignore.case = TRUE)])
    gpu  <- grp("gpu|aisc|sdle")
    mem  <- grp("smp|mem|bigmem")
    cpu  <- grp("batch|amd|main|cpu")
    dev  <- grp("container|dev")
    bits <- c(
      if (length(gpu)) paste0("GPU/AI: ", paste(gpu, collapse = ", ")),
      if (length(mem)) paste0("high-memory: ", paste(mem, collapse = ", ")),
      if (length(cpu)) paste0("general compute: ",
                              paste(cpu, collapse = ", ")),
      if (length(dev)) paste0("containers: ", paste(dev, collapse = ", ")))
    if (length(bits)) out$partition_guide <- paste(bits, collapse = " | ")
  }
  out
}

cops_user_warning_data <- function(user, incident = NULL, txn = NULL,
                                   template = NULL, extra = list()) {
  # The incident's node is a login-tier agent — prefer its LDAP
  # reachability for the render-time directory fill.
  user <- cops_uwarn_ldap_fill(
    user, node = cops_or_dash(incident$node, ""))
  balance <- suppressWarnings(as.integer(user$reputation_credit))
  # Never substitute a default balance when the authoritative ledger
  # value is unreadable — callers must fail the notice safely instead.
  if (is.na(balance)) return(NULL)
  credit_before <- if (!is.null(txn)) as.integer(txn$credit_before) else balance
  credit_after  <- if (!is.null(txn)) as.integer(txn$credit_after) else balance
  points <- if (!is.null(txn)) max(0L, -as.integer(txn$points)) else 0L
  signed <- if (!is.null(txn)) as.integer(txn$points) else 0L
  inc <- incident %||% list()
  ev <- tryCatch(
    jsonlite::fromJSON(cops_or_dash(inc$evidence_json, "{}"),
                       simplifyVector = FALSE),
    error = function(e) list())
  notice_sev <- toupper(cops_or_dash(
    if (!is.null(template)) template$severity else "", "INFO"))
  ugroups <- tryCatch(jsonlite::fromJSON(
    cops_or_dash(user$groups_json, "[]")), error = function(e) character(0))
  uslurm <- tryCatch(jsonlite::fromJSON(
    cops_or_dash(user$slurm_json, "[]"), simplifyVector = FALSE),
    error = function(e) NULL)
  slurm_info <- cops_uwarn_slurm_info(
    cops_or_dash(inc$node, ""), cops_or_dash(user$network_id, ""))
  base <- list(
    user_id = cops_or_dash(user$canonical_user_id, ""),
    username = cops_or_dash(user$network_id, ""),
    user_groups = {
      # SSSD/NSS groups from the node agent first, then the primary
      # group, then Slurm accounts when no unix group data exists.
      if (length(ugroups)) paste(ugroups, collapse = ", ")
      else if (nzchar(cops_or_dash(user$primary_group, "")))
        user$primary_group
      else if (is.list(uslurm) && length(uslurm$accounts %||% NULL))
        paste(uslurm$accounts, collapse = ", ")
      else "no group on record"
    },
    slurm_accounts = if (is.list(uslurm) && length(uslurm$accounts %||% NULL))
      paste(uslurm$accounts, collapse = ", ") else
      "no Slurm accounts observed",
    partition_list = slurm_info$partition_list,
    partition_guide = cops_or_dash(
      slurm_info$partition_guide, "see cluster documentation"),
    workload = cops_or_dash(
      ev$workload %||% ev$workload_class %||% NULL,
      "unclassified process"),
    display_name = cops_uwarn_friendly_name(
      user$display_name, user$network_id %||% "there"),
    recipient_email = cops_uwarn_resolve_email(user)$email,
    cluster = cops_uwarn_cluster(inc$cluster, inc$node,
                                 slurm_info$cluster_name),
    hostname = cops_or_dash(inc$node, "your HPC login session"),
    incident_id = cops_or_dash(inc$incident_id, "(not assigned)"),
    policy_id = cops_or_dash(inc$policy_id, ""),
    policy_name = cops_or_dash(inc$policy_name,
                               cops_or_dash(inc$policy_id, "cluster policy")),
    policy_display = cops_humanize_id(cops_or_dash(
      inc$policy_name, cops_or_dash(inc$policy_id, "cluster policy"))),
    incident_severity = toupper(cops_or_dash(inc$severity, "INFO")),
    notice_severity = notice_sev,
    violation_description = {
      pid <- cops_or_dash(inc$policy_id, "")
      desc <- cops_or_dash(inc$description, "Policy violation confirmed.")
      if (nzchar(pid)) gsub(pid, cops_humanize_id(pid), desc, fixed = TRUE) else desc
    },
    incident_time = cops_or_dash(inc$created_at, cops_users_now()),
    status = cops_or_dash(inc$status, ""),
    evidence_collected_at = cops_or_dash(inc$updated_at, ""),
    measured_value = cops_or_dash(inc$measured_value, "not recorded"),
    threshold = cops_or_dash(inc$threshold, "the policy threshold"),
    duration = cops_or_dash(inc$duration, "the observation window"),
    impact_summary = cops_or_dash(inc$impact_summary,
                                  "Shared-node resource policy impact."),
    recommended_action = cops_or_dash(
      extra$recommended_action,
      paste0("Move computational work off the login node — run it on a ",
             "compute node via Slurm:\n\n",
             "```\n",
             "srun --pty --time=01:00:00 bash     # interactive session\n",
             "sbatch <your-job-script>          # batch job\n",
             "```\n\n",
             if (nzchar(cops_or_dash(slurm_info$partition_guide, "")))
               paste0("Partitions on this cluster — ",
                      slurm_info$partition_guide, ".\n") else
               "Pick the partition for the workload — high-memory -> smp, ",
             if (!nzchar(cops_or_dash(slurm_info$partition_guide, "")))
               "AI/GPU -> a GPU partition, general compute -> main.\n" else "",
             "Guide: 'Running Jobs — srun & sbatch' in COPS Documentation",
             # Institutional help link — case.edu deployment profile only.
             if (identical(tolower(tryCatch(
                 cops_site()$institutional_domain,
                 error = function(e) "")), "case.edu"))
               "; full cluster docs: https://sites.google.com/a/case.edu/hpcc/"
             else "")),
    credit_before = credit_before,
    points_deducted = points,
    signed_credit_change = sprintf("%+d", signed),
    credit_after = credit_after,
    credit_max = COPS_CREDIT_MAX,
    credit_impact = if (points > 0L) {
      sprintf("%d points deducted — balance now %d/%d (%s)",
              points, credit_after, COPS_CREDIT_MAX,
              tolower(cops_reputation_category(credit_after)))
    } else {
      sprintf("none — balance unchanged at %d/%d (%s)",
              credit_after, COPS_CREDIT_MAX,
              tolower(cops_reputation_category(credit_after)))
    },
    reputation_category = cops_reputation_category(credit_after),
    repeat_count = as.integer(cops_or_dash(inc$repeat_count, 0)),
    resource_type = cops_or_dash(inc$policy_type, "resource"),
    process_name = cops_or_dash(ev$comm, "not identified"),
    process_pid = cops_or_dash(ev$pid, ""),
    process_duration = {
      ds <- suppressWarnings(as.numeric(cops_or_dash(ev$duration_s, "")))
      if (is.na(ds)) cops_or_dash(inc$duration, "the observation window")
      else if (ds >= 3600) sprintf("%.1f hours", ds / 3600)
      else if (ds >= 60) sprintf("%.0f minutes", ds / 60)
      else sprintf("%.0f seconds", ds)
    },
    detection_confidence = cops_or_dash(ev$confidence, ""),
    classification_label = cops_humanize_id(
      cops_or_dash(ev$label, ev$classification %||% "")),
    gpu_identifier = cops_or_dash(ev$gpu, "your Slurm GPU allocation"),
    allocation_reference = cops_or_dash(ev$allocation, "your Slurm allocation"),
    workload_classification = cops_or_dash(cops_humanize_id(
      ev$classification %||% ""), "not classified"),
    deduction_schedule = cops_uwarn_deduction_schedule(),
    incident_url = cops_uwarn_app_url(paste0(
      "#workloads/incidents/", cops_or_dash(inc$incident_id, ""))),
    user_incidents_url = cops_uwarn_app_url(paste0(
      "#workloads/users/", cops_or_dash(user$canonical_user_id, ""))),
    credit_history_url = cops_uwarn_app_url(paste0(
      "#workloads/users/", cops_or_dash(user$canonical_user_id, ""),
      "/credits")),
    template_id = cops_or_dash(if (!is.null(template)) template$template_id
                               else "", ""),
    template_version = as.integer(
      cops_or_dash(if (!is.null(template)) template$version else 1L, 1L)),
    message_id = "",
    adjustment_type = "", adjustment_reason = "",
    adjustment_time = cops_users_now(),
    credits_restored = "", review_reason = "",
    resolution_summary = "", resolved_at = "")
  modifyList(base, extra)
}

#' Idempotency key: incident | credit transaction | notice type | recipient.
cops_uwarn_idem_key <- function(incident_id, credit_txn_id, notice_type,
                                recipient, resend_id = NULL) {
  parts <- c("uw", cops_or_dash(incident_id, "none"),
             cops_or_dash(credit_txn_id, "none"),
             cops_or_dash(notice_type, "notice"),
             tolower(cops_or_dash(recipient, "none")))
  if (nzchar(cops_or_dash(resend_id, ""))) {
    parts <- c(parts, paste0("resend|", resend_id))
  }
  paste(parts, collapse = "|")
}

#' Rate/cooldown/verified-recipient gate.  Returns list(ok, reason).
#' Deliberate admin resends bypass the cooldown but still count toward
#' the per-day rate limit.
cops_uwarn_gate <- function(user, origin = "manual", bypass_cooldown = FALSE) {
  cfg <- cops_uwarn_cfg()
  if (!isTRUE(cfg$enabled)) return(list(ok = FALSE, reason = "disabled"))
  resolved <- cops_uwarn_resolve_email(user, cfg)
  if (!nzchar(resolved$email))
    return(list(ok = FALSE, reason = "missing_email"))
  # A domain-fallback address is the canonical mailbox by construction —
  # the verified-recipient requirement only gates foreign/stored addresses.
  if (isTRUE(cfg$require_verified_recipient) && !isTRUE(resolved$fallback) &&
      !isTRUE(as.integer(user$email_verified) == 1L))
    return(list(ok = FALSE, reason = "unverified_recipient"))
  # Manual sends/resends are deliberate admin actions — never gated by
  # cooldown or the daily cap.  Automatic notices keep both limits so a
  # rule loop cannot spam a user.
  if (identical(origin, "manual")) return(list(ok = TRUE, reason = ""))
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  now <- Sys.time()
  since_cd <- format(now - cfg$cooldown_hours * 3600,
                     "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
  cd <- DBI::dbGetQuery(con, paste0(
    "SELECT notice_id FROM user_notice_log WHERE canonical_user_id = ? ",
    "AND queued_at > ? LIMIT 1"),
    list(user$canonical_user_id, since_cd))
  if (nrow(cd) && !isTRUE(bypass_cooldown))
    return(list(ok = FALSE, reason = "cooldown"))
  today <- format(now, "%Y-%m-%d", tz = "UTC")
  cnt <- DBI::dbGetQuery(con, paste0(
    "SELECT COUNT(*) AS n FROM user_notice_log WHERE canonical_user_id = ? ",
    "AND substr(queued_at, 1, 10) = ?"),
    list(user$canonical_user_id, today))$n[1]
  if (cnt >= cfg$max_per_user_per_day)
    return(list(ok = FALSE, reason = "rate_limited"))
  list(ok = TRUE, reason = "")
}

#' Queue one warning through the shared outbox and log the linkage.
#' Pure send primitive — callers hold the permission check.
cops_user_warning_queue <- function(user, template, data,
                                    origin = "manual", actor = NULL,
                                    incident_id = NULL, credit_txn_id = NULL,
                                    note = NULL, trigger = NULL,
                                    resend_of = NULL, resend_id = NULL,
                                    reason = NULL) {
  # Manual sends are deliberate one-off actions — every click queues a
  # real notice, so the idempotency key gets a unique nonce instead of
  # deduplicating against an earlier identical send.
  if (identical(origin, "manual") && !nzchar(cops_or_dash(resend_id, "")))
    resend_id <- cops_users_txn_id("clk")
  idem <- cops_uwarn_idem_key(incident_id, credit_txn_id,
                              template$template_id, user$email, resend_id)
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  dup <- DBI::dbGetQuery(con,
    "SELECT notice_id, message_id FROM user_notice_log WHERE dedupe_key = ?",
    list(idem))
  if (nrow(dup)) {
    return(list(ok = FALSE, suppressed = "duplicate",
                notice_id = dup$notice_id[1], message_id = dup$message_id[1]))
  }
  notice_id <- cops_users_txn_id("uw")
  rendered <- cops_user_warning_render(template$template_id, data)
  if (is.null(rendered)) return(list(ok = FALSE, suppressed = "render_failed"))
  msg_id <- tryCatch(
    cops_notify_queue(
      recipient = data$recipient_email, template = template$template_id,
      subject = rendered$subject, body_text = rendered$text,
      body_html = rendered$html, dedupe_key = idem,
      cc = cops_uwarn_cfg()$cc_recipients),
    error = function(e) structure(list(), class = "cops_queue_error",
                                  message = conditionMessage(e)))
  if (inherits(msg_id, "cops_queue_error") || is.null(msg_id) ||
      !nzchar(cops_or_dash(msg_id, ""))) {
    # A racing writer may have committed the same idempotency key to the
    # outbox between our dup-check and the insert — re-check before
    # reporting a hard failure.
    raced <- DBI::dbGetQuery(con,
      "SELECT notice_id, message_id FROM user_notice_log WHERE dedupe_key = ?",
      list(idem))
    if (nrow(raced))
      return(list(ok = FALSE, suppressed = "duplicate",
                  notice_id = raced$notice_id[1],
                  message_id = raced$message_id[1]))
    return(list(ok = FALSE, suppressed = "queue_failed",
                error = cops_or_dash(attr(msg_id, "message"), "")))
  }
  ins <- tryCatch(
    DBI::dbExecute(con, paste0(
      "INSERT INTO user_notice_log (notice_id, message_id, canonical_user_id, ",
      "recipient, template_id, template_version, incident_id, credit_txn_id, ",
      "notice_severity, credit_before, credit_after, origin, actor, ",
      "trigger_source, note, dedupe_key, resend_of, reason, status, queued_at) ",
      "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
      list(notice_id, as.character(msg_id), user$canonical_user_id,
           data$recipient_email,
           template$template_id, as.integer(template$version),
           cops_users_na(incident_id), cops_users_na(credit_txn_id),
           toupper(cops_or_dash(template$severity, "INFO")),
           as.integer(data$credit_before), as.integer(data$credit_after),
           origin, cops_or_dash(actor, ""), cops_or_dash(trigger, origin),
           cops_or_dash(note, ""), idem, cops_users_na(resend_of),
           cops_or_dash(reason, ""),
           "queued", cops_users_now())),
    error = function(e) e)
  if (inherits(ins, "error")) {
    raced <- DBI::dbGetQuery(con,
      "SELECT notice_id, message_id FROM user_notice_log WHERE dedupe_key = ?",
      list(idem))
    if (nrow(raced))
      return(list(ok = FALSE, suppressed = "duplicate",
                  notice_id = raced$notice_id[1],
                  message_id = raced$message_id[1]))
    return(list(ok = FALSE, suppressed = "log_failed",
                error = conditionMessage(ins)))
  }
  tryCatch(cops_audit_log("user.warning.send", actor = actor,
                          target = user$network_id,
                          result = paste0("queued:", template$template_id),
                          detail = notice_id),
           error = function(e) NULL)
  # Drain immediately — no periodic outbox timer exists, so a queued warning
  # could otherwise sit PENDING until an unrelated notification flushes.
  # A drain failure must never fail the confirm; the message stays queued.
  if (exists("cops_notify_process_outbox", mode = "function")) {
    tryCatch(cops_notify_process_outbox(message_ids = as.character(msg_id)),
             error = function(e) NULL)
  }
  list(ok = TRUE, notice_id = notice_id, message_id = as.character(msg_id),
       subject = rendered$subject)
}

#' Build the full send-decision preview without queueing.
cops_user_warning_preview <- function(user, template_id, incident = NULL,
                                      txn = NULL, extra = list()) {
  tpl <- cops_user_warning_template_get(template_id)
  if (is.null(tpl)) return(list(ok = FALSE, reason = "unknown_template"))
  data <- cops_user_warning_data(user, incident, txn, tpl, extra)
  rendered <- cops_user_warning_render(template_id, data)
  if (is.null(rendered)) return(list(ok = FALSE, reason = "render_failed"))
  gate <- cops_uwarn_gate(user)
  resolved <- cops_uwarn_resolve_email(user)
  list(ok = TRUE, rendered = rendered, data = data,
       recipient = resolved$email,
       recipient_verified = isTRUE(as.integer(user$email_verified) == 1L),
       recipient_fallback = isTRUE(resolved$fallback),
       sendable = isTRUE(gate$ok), gate_reason = gate$reason)
}

#' Pick the catalog template for a confirmed incident.
cops_uwarn_template_for_incident <- function(incident) {
  sev <- toupper(cops_or_dash(incident$severity, "INFO"))
  if (sev == "CRITICAL") return("user_critical_violation")
  if (sev == "WARNING") return("user_first_warning")
  if (sev == "INFO") return("user_usage_advisory")
  if (as.integer(cops_or_dash(incident$repeat_count, 0)) > 1L)
    return("user_repeat_violation")
  ptype <- cops_or_dash(incident$policy_type, "")
  map <- c(cpu = "user_cpu_violation", user_cpu = "user_cpu_violation",
           memory = "user_memory_violation",
           user_memory = "user_memory_violation",
           gpu = "user_gpu_violation",
           ai_workload = "user_ai_policy_violation")
  cops_or_dash(unname(map[ptype]), "user_first_warning")
}

#' Bypass the manual review gate when the incident's mapped notice
#' template is opted into automatic delivery: the incident confirms
#' itself as "system" (same deduction + atomic transition as a human
#' confirm) and the notice dispatches in the same action.  Templates
#' still demanding human eyes — auto_mode manual/observe or
#' require_admin_confirm — keep the pending gate.  Returns the incident
#' row (confirmed or unchanged pending).
cops_uwarn_auto_confirm <- function(incident) {
  if (is.null(incident) ||
      !cops_or_dash(incident$status, "") %in% c("pending", "under_review"))
    return(incident)
  tpl <- cops_user_warning_template_get(
    cops_uwarn_template_for_incident(incident))
  if (is.null(tpl) ||
      !identical(cops_or_dash(tpl$auto_mode, ""), "automatic") ||
      isTRUE(as.integer(tpl$require_admin_confirm) == 1L))
    return(incident)
  txn <- cops_credit_deduct_incident(incident, actor = "system")
  if (cops_txn_failed(txn) && !identical(cops_txn_reason(txn), "duplicate"))
    return(incident)
  claimed <- cops_user_incident_transition(
    incident$incident_id, c("pending", "under_review"), "confirmed",
    list(confirmed_by = "system",
         confirmed_at = cops_users_now(),
         impact_class = cops_or_dash(incident$impact_class,
                                   "policy_breach_only"),
         credit_txn_id = if (!is.null(txn)) txn$txn_id
                         else incident$credit_txn_id))
  if (!isTRUE(claimed)) return(incident)
  cops_users_init()
  con <- cops_users_db(); on.exit(DBI::dbDisconnect(con), add = TRUE)
  DBI::dbExecute(con, paste0(
    "UPDATE users SET confirmed_violations = confirmed_violations + 1, ",
    "updated_at = ? WHERE canonical_user_id = ?"),
    list(cops_users_now(), incident$canonical_user_id))
  tryCatch(cops_audit_log("reputation.incident.confirm", actor = "system",
                          target = incident$incident_id,
                          result = paste0("auto;deduct:",
                                          if (!is.null(txn)) -txn$points
                                          else 0)),
           error = function(e) NULL)
  updated <- cops_incident_get(incident$incident_id)
  updated$uwarn_dispatch <- tryCatch(
    cops_uwarn_dispatch_incident(updated, txn = txn, actor = "system"),
    error = function(e) list(ok = FALSE, reason = conditionMessage(e)))
  updated
}

#' Zero-human-intervention pipeline: every sweep scans live `firing`
#' findings — one whose mapped notice template is fully automatic gets
#' promoted into an incident, self-confirmed as "system", and the notice
#' dispatches in the same sweep.  Scanning steady state (not just the
#' cycle's transitions) keeps the pipeline self-healing: findings that
#' fired before a template flipped to automatic, or whose earlier
#' attempt hit a transient lock, are picked up on the next pass.
#' Templates that still want a human (manual/observe mode, or
#' require_admin_confirm) keep the manual promote+confirm path.
#' `max` bounds per-sweep work like the notify cap; a backlog drains
#' oldest-first across cycles.  Per-finding failures are swallowed —
#' a bad row must never stall the evaluator cycle.
cops_uwarn_auto_promote <- function(max = 20L) {
  if (!exists("cops_uwarn_cfg", mode = "function") ||
      !isTRUE(cops_uwarn_cfg()$enabled)) return(invisible(0L))
  con <- tryCatch(cops_workload_db(), error = function(e) NULL)
  if (is.null(con)) return(invisible(0L))
  on.exit(try(DBI::dbDisconnect(con), silent = TRUE), add = TRUE)
  fids <- tryCatch(DBI::dbGetQuery(con, paste0(
    "SELECT finding_id FROM workload_findings WHERE state = 'firing' ",
    "ORDER BY last_seen"))$finding_id, error = function(e) character(0))
  if (!length(fids)) return(invisible(0L))
  max <- suppressWarnings(as.integer(max))
  if (!is.finite(max) || max < 1L) max <- 20L
  n <- 0L
  for (fid in fids) {
    if (n >= max) break
    tryCatch({
      row <- DBI::dbGetQuery(con,
        "SELECT * FROM workload_findings WHERE finding_id = ?", list(fid))
      if (!nrow(row)) next
      finding <- as.list(row[1, , drop = FALSE])
      if (isTRUE(as.integer(finding$dry_run) == 1L) ||
          identical(cops_or_dash(finding$state, ""), "suppressed")) next
      uname <- cops_or_dash(finding$user, "")
      if (!nzchar(uname)) next
      # Pre-check the base (repeat_count=1) mapping — only fully
      # automatic templates auto-promote.  Repeat offenders re-map to
      # the manual repeat template inside cops_uwarn_auto_confirm and
      # the incident parks pending for human review — the escalation
      # gate stays intact.
      tpl <- cops_user_warning_template_get(
        cops_uwarn_template_for_incident(
          list(severity = finding$severity,
               policy_type = finding$policy_type, repeat_count = 1L)))
      if (is.null(tpl) ||
          !identical(cops_or_dash(tpl$auto_mode, ""), "automatic") ||
          isTRUE(as.integer(tpl$require_admin_confirm) == 1L)) next
      user <- cops_user_get(network_id = uname)
      if (is.null(user) && exists("cops_user_sync", mode = "function")) {
        sync <- cops_user_sync(uname,
          asset = list(hostname = cops_or_dash(finding$node, ""),
                       cluster = ""), actor = "system")
        if (isTRUE(sync$ok)) user <- cops_user_get(network_id = uname)
      }
      if (is.null(user)) next
      inc <- cops_incident_from_finding(finding, user$canonical_user_id)
      was_open <- cops_or_dash(inc$status, "") %in%
        c("pending", "under_review")
      inc <- cops_uwarn_auto_confirm(inc)
      if (was_open &&
          identical(cops_or_dash(inc$status, ""), "confirmed")) {
        n <- n + 1L
        # One retry absorbs transient DB-lock contention (the notify
        # worker's long write windows) — a swallowed queue failure must
        # not silently lose the violation mail.
        if (!isTRUE(inc$uwarn_dispatch$dispatched)) {
          Sys.sleep(3)
          inc$uwarn_dispatch <- tryCatch(
            cops_uwarn_dispatch_incident(inc, actor = "system"),
            error = function(e) list(ok = FALSE,
                                     reason = conditionMessage(e)))
        }
      }
    }, error = function(e) NULL)
  }
  invisible(n)
}

#' Automatic dispatch after a credit transaction commits (or for
#' zero-deduction confirmed incidents).  Respects the template's
#' auto_mode and critical-review requirement.
cops_uwarn_dispatch_incident <- function(incident, txn = NULL, user = NULL,
                                         actor = "system") {
  cfg <- cops_uwarn_cfg()
  if (is.null(user)) {
    user <- cops_user_get(canonical_user_id = incident$canonical_user_id)
  }
  if (is.null(user)) return(list(ok = FALSE, reason = "no_user"))
  template_id <- cops_uwarn_template_for_incident(incident)
  tpl <- cops_user_warning_template_get(template_id)
  if (is.null(tpl)) return(list(ok = FALSE, reason = "unknown_template"))
  mode <- cops_or_dash(tpl$auto_mode, cfg$default_mode)
  if (mode == "manual")
    return(list(ok = TRUE, dispatched = FALSE, reason = "manual_mode"))
  if (mode == "observe") {
    cops_uwarn_log_suppressed(user, tpl, incident, txn, "observe_only")
    return(list(ok = TRUE, dispatched = FALSE, reason = "observe_only"))
  }
  if (isTRUE(as.integer(tpl$require_admin_confirm) == 1L)) {
    cops_uwarn_log_suppressed(user, tpl, incident, txn,
                            "requires_admin_review")
    return(list(ok = TRUE, dispatched = FALSE,
                reason = "requires_admin_review"))
  }
  gate <- cops_uwarn_gate(user, origin = "automatic")
  if (!isTRUE(gate$ok)) {
    cops_uwarn_log_suppressed(user, tpl, incident, txn, gate$reason)
    return(list(ok = TRUE, dispatched = FALSE, reason = gate$reason))
  }
  data <- cops_user_warning_data(user, incident, txn, tpl)
  out <- cops_user_warning_queue(
    user, tpl, data, origin = "automatic", actor = actor,
    incident_id = incident$incident_id,
    credit_txn_id = if (!is.null(txn)) txn$txn_id else NULL,
    trigger = "incident_confirm")
  if (!isTRUE(out$ok)) {
    cops_uwarn_log_suppressed(user, tpl, incident, txn,
                            cops_or_dash(out$suppressed, "queue_failed"))
    return(list(ok = TRUE, dispatched = FALSE,
                reason = cops_or_dash(out$suppressed, "queue_failed")))
  }
  list(ok = TRUE, dispatched = TRUE, notice_id = out$notice_id,
       template_id = template_id)
}

cops_uwarn_log_suppressed <- function(user, template, incident = NULL,
                                      txn = NULL, reason = "") {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  nid <- cops_users_txn_id("uw")
  DBI::dbExecute(con, paste0(
    "INSERT INTO user_notice_log (notice_id, message_id, canonical_user_id, ",
    "recipient, template_id, template_version, incident_id, credit_txn_id, ",
    "notice_severity, credit_before, credit_after, origin, actor, ",
    "trigger_source, dedupe_key, reason, status, queued_at) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
    list(nid, nid, user$canonical_user_id, cops_or_dash(user$email, ""),
         template$template_id, as.integer(template$version),
         cops_users_na(incident$incident_id),
         cops_users_na(if (!is.null(txn)) txn$txn_id else NULL),
         toupper(cops_or_dash(template$severity, "INFO")),
         suppressWarnings(as.integer(user$reputation_credit)),
         suppressWarnings(as.integer(user$reputation_credit)),
         "automatic", "system", "incident_confirm",
         paste0("supp|", nid), reason, "suppressed", cops_users_now()))
  invisible(TRUE)
}

cops_uwarn_notice_history <- function(canonical_user_id = NULL, limit = 200) {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  if (!is.null(canonical_user_id)) {
    DBI::dbGetQuery(con, paste0(
      "SELECT * FROM user_notice_log WHERE canonical_user_id = ? ",
      "ORDER BY queued_at DESC LIMIT ?"),
      list(canonical_user_id, as.integer(limit)))
  } else {
    DBI::dbGetQuery(con, paste0(
      "SELECT * FROM user_notice_log ORDER BY queued_at DESC LIMIT ?"),
      list(as.integer(limit)))
  }
}
