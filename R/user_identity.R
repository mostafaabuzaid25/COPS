# =============================================================================
# user_identity.R — Read-only HPC user identity resolution.
#
# Resolution path (per spec):
#   CWRU LDAP → node SSSD/NSS → COPS agent user-lookup API → registry.
# The agent endpoint runs `getent passwd`, `id`, `id -nG` on the node.
# Email is NEVER guessed: only a directory-provided attribute or an
# explicit admin verification marks email_verified.
# =============================================================================

#' Lookup failure sentinel — error_code travels on the object.
cops_lookup_fail <- function(code) {
  structure(list(), class = "cops_lookup_fail", error_code = code)
}
cops_lookup_failed <- function(x) is.null(x) || inherits(x, "cops_lookup_fail")
cops_lookup_error <- function(x) cops_or_dash(attr(x, "error_code"), "failed")

#' GET one agent endpoint with candidate-URL failover.  Mirrors the
#' cops_workload_fetch transport contract; `fetch_fn` is the test seam.
cops_user_agent_get <- function(asset, path, fetch_fn = NULL, timeout = 15L) {
  if (!is.null(fetch_fn)) {
    res <- tryCatch(fetch_fn(asset, path), error = function(e) structure(
      list(), class = "cops_fetch_error", error_code = "fetch_error",
      message = conditionMessage(e)))
    if (inherits(res, "cops_fetch_error") || !is.null(res$error_code))
      return(list(ok = FALSE,
                  error_code = cops_or_dash(res$error_code, "fetch_error")))
    return(list(ok = TRUE, payload = res))
  }
  urls <- tryCatch(cops_agent_url_candidates(asset, path),
                   error = function(e) NULL)
  if (is.null(urls) || !length(urls))
    return(list(ok = FALSE, error_code = "no_route"))
  tls <- tryCatch(cops_agent_tls(asset), error = function(e) NULL)
  token <- tryCatch(cops_or_dash(cops_agent_token(asset), ""),
                    error = function(e) "")
  last_err <- "backend_unreachable"
  for (url in urls) {
    res <- tryCatch(cops_curl_get_json(url, token = token, timeout = timeout,
                                       ca = tls$ca, cert = tls$cert,
                                       key = tls$key),
                    error = function(e) structure(
                      list(), class = "cops_fetch_error",
                      error_code = "fetch_error",
                      message = conditionMessage(e)))
    if (!inherits(res, "cops_fetch_error") && !is.null(res) &&
        isTRUE(res$ok) && is.null(res$error_code))
      return(list(ok = TRUE, payload = res$output %||% list()))
    last_err <- cops_or_dash(res$error_code, "backend_unreachable")
  }
  list(ok = FALSE, error_code = last_err)
}

#' Resolve `username` on `asset` via the agent read-only lookup API.
#' Returns normalized identity record or NULL + attr(error_code).
cops_user_lookup_agent <- function(asset, username, fetch_fn = NULL,
                                   timeout = 15L) {
  uname <- trimws(cops_or_dash(username, ""))
  if (!nzchar(uname) || !grepl("^[a-zA-Z0-9._-]{1,64}\\$?$", uname))
    return(cops_lookup_fail("invalid_username"))
  path <- paste0("/api/v1/agent/user-lookup?username=",
                 utils::URLencode(uname, reserved = TRUE))
  res <- cops_user_agent_get(asset, path, fetch_fn = fetch_fn,
                             timeout = timeout)
  if (!isTRUE(res$ok))
    return(cops_lookup_fail(cops_or_dash(res$error_code, "fetch_error")))
  payload <- res$payload %||% list()
  data <- payload$data %||% payload
  if (identical(cops_or_dash(data$status, ""), "not_found"))
    return(cops_lookup_fail("not_found"))
  rec <- data$user %||% NULL
  if (is.null(rec)) return(cops_lookup_fail("no_user"))
  cops_user_identity_normalize(rec, source = "agent_nss",
                             node = cops_or_dash(asset$hostname,
                                                  asset$name %||% ""),
                             cluster = cops_or_dash(asset$cluster, ""))
}

#' Local read-only `getent`/`id` on the COPS host.  Reachable only when the
#' deployment explicitly opts in via COPS_USERS_LOCAL_NSS (dev/test); the
#' production path is always the protected node's agent user-lookup API.
cops_user_lookup_local <- function(username) {
  uname <- trimws(cops_or_dash(username, ""))
  if (!nzchar(uname) || !grepl("^[a-zA-Z0-9._-]{1,64}\\$?$", uname))
    return(cops_lookup_fail("invalid_username"))
  run_one <- function(args) {
    tryCatch({
      r <- cops_safe_process_run("getent", args, timeout = 10)
      if (r$status == 0) r$stdout else ""
    }, error = function(e) "")
  }
  line <- trimws(run_one(c("passwd", uname)))
  if (!nzchar(line)) return(cops_lookup_fail("not_found"))
  parts <- strsplit(line, ":", fixed = TRUE)[[1]]
  if (length(parts) < 7) return(cops_lookup_fail("parse_error"))
  gecos <- sub(",.*$", "", parts[6])
  gid <- suppressWarnings(as.integer(parts[4]))
  groups <- tryCatch({
    r <- cops_safe_process_run("id", c("-nG", uname), timeout = 10)
    if (r$status == 0) strsplit(trimws(r$stdout), "\\s+")[[1]] else character(0)
  }, error = function(e) character(0))
  pgrp <- tryCatch({
    r <- cops_safe_process_run("id", c("-gn", uname), timeout = 10)
    if (r$status == 0) trimws(r$stdout) else ""
  }, error = function(e) "")
  cops_user_identity_normalize(
    list(username = parts[1],
         uid = suppressWarnings(as.integer(parts[3])),
         gid = gid, gecos = parts[6],
         display_name = if (nzchar(gecos)) gecos else parts[1],
         primary_group = pgrp, groups = groups),
    source = "local_nss")
}

#' NSS/SSSD placeholder GECOS — "LDAP User", "mxa1026 LDAP User",
#' "mxa1026 LDAP" (provider tag without the User tail), "System User",
#' bare "User" — is boilerplate, never a person's name.  Strip the
#' placeholder tail; empty residue means the record carried no name at
#' all (callers then fall back to the username).
cops_user_strip_placeholder_name <- function(dn) {
  dn <- trimws(cops_or_dash(dn, ""))
  dn <- trimws(sub("\\s+(ldap|system|unix|nss|ads?|adfs)(\\s+users?)?$",
                   "", dn, ignore.case = TRUE, perl = TRUE))
  if (grepl("^((ldap|system|unix|nss|ads?|adfs)\\s+)?users?$", dn,
            ignore.case = TRUE) ||
      grepl("^(ldap|system|unix|nss|ads?|adfs)$", dn, ignore.case = TRUE)) dn <- ""
  dn
}

#' Normalize an NSS record into the canonical registry shape.
cops_user_identity_normalize <- function(rec, source = "", node = "",
                                         cluster = "") {
  groups <- rec$groups %||% character(0)
  clusters <- unique(c(cluster[nzchar(cluster)],
                       cops_or_dash(rec$cluster, "")))
  list(
    network_id = cops_or_dash(rec$username, ""),
    display_name = cops_or_dash(
      cops_user_strip_placeholder_name(rec$display_name),
      rec$username %||% ""),
    # NSS never carries mail/title/department — leave NULL so the email
    # stays unverified instead of guessing user@domain.
    email = rec$email, email_verified = FALSE, email_source = "",
    title = rec$title, department = rec$department,
    uid = suppressWarnings(as.integer(rec$uid)),
    gid = suppressWarnings(as.integer(rec$gid)),
    primary_group = cops_or_dash(rec$primary_group, ""),
    groups_json = jsonlite::toJSON(groups, auto_unbox = TRUE),
    slurm_json = jsonlite::toJSON(rec$slurm %||% list(),
                                  auto_unbox = TRUE),
    clusters_json = jsonlite::toJSON(clusters, auto_unbox = TRUE),
    directory_source = source,
    sync_status = "ok")
}

#' Node-observed identity from agent telemetry.  The workload poller's
#' `user-activity` samples carry (user, uid) per protected node — a real
#' verified mapping from that node, distinct provenance from both NSS
#' user-lookup and LDAP metadata.
cops_user_telemetry_identity <- function(network_id) {
  uname <- cops_or_dash(network_id, "")
  if (!nzchar(uname)) return(NULL)
  con <- tryCatch(cops_workload_db(), error = function(e) NULL)
  if (is.null(con)) return(NULL)
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
          add = TRUE)
  row <- tryCatch(DBI::dbGetQuery(con, paste0(
      "SELECT node, uid, MAX(collected_at) AS seen FROM workload_users ",
      "WHERE user = ? AND uid IS NOT NULL GROUP BY node ",
      "ORDER BY seen DESC LIMIT 1"),
      list(uname)), error = function(e) NULL)
  if (is.null(row) || !nrow(row)) return(NULL)
  list(node = cops_or_dash(row$node[1], ""),
       uid = suppressWarnings(as.integer(row$uid[1])),
       seen_at = cops_or_dash(row$seen[1], ""))
}

#' Resolve a user and upsert into the canonical registry.
#'
#' Source contract (provenance stays distinct per spec):
#'  - unix identity (uid/gid/groups/slurm) comes only from the protected
#'    node's agent user-lookup API — or management-host NSS when the
#'    deployment explicitly opts in via COPS_USERS_LOCAL_NSS (dev/test).
#'  - directory attributes (display name, mail, title, department) come from
#'    the read-only CWRU LDAP adapter (site `directory:` block); a
#'    directory-provided mail address is institutionally verified.
#' A node-only unix record and a directory-only profile are both valid; a
#' full profile merges both, each with its own provenance row.
cops_user_sync <- function(username, asset = NULL, fetch_fn = NULL,
                           ldap_fn = NULL, actor = NULL, web_fn = NULL) {
  err <- "agent_required"
  rec <- NULL
  if (!is.null(asset)) {
    rec <- cops_user_lookup_agent(asset, username, fetch_fn = fetch_fn)
    if (!cops_lookup_failed(rec)) {
      err <- NULL
      # Slurm association data: the jobs endpoint carries the account
      # per job — merge the observed accounts + live job counts into
      # the profile's slurm_json alongside the agent NSS record.
      sj <- tryCatch(
        cops_user_agent_get(asset, "/api/v1/slurm/jobs",
                            fetch_fn = fetch_fn, timeout = 15L),
        error = function(e) NULL)
      jobs <- tryCatch(sj$payload$data$jobs %||% sj$data$jobs,
                       error = function(e) NULL)
      cn <- tryCatch(
        cops_user_agent_get(asset, "/api/v1/slurm/cluster_name",
                            fetch_fn = fetch_fn, timeout = 10L),
        error = function(e) NULL)
      cname <- tryCatch(cn$payload$data$cluster_name %||%
                        cn$data$cluster_name %||% cn$payload$data$name,
                        error = function(e) NULL)
      if (nzchar(cops_or_dash(cname, "")) &&
          !nzchar(cops_or_dash(rec$cluster, ""))) {
        rec$cluster <- cname
      }
      if (!is.null(jobs) && length(jobs)) {
        mine <- Filter(function(j)
          identical(cops_or_dash(j$user, ""), username), jobs)
        if (length(mine)) {
          rec$slurm <- list(
            accounts = sort(unique(vapply(
              mine, function(j) cops_or_dash(j$account, ""), character(1)))),
            running_jobs = sum(vapply(mine, function(j)
              cops_or_dash(j$state, "") %in% c("RUNNING", "COMPLETING"),
              logical(1))),
            pending_jobs = sum(vapply(mine, function(j)
              identical(cops_or_dash(j$state, ""), "PENDING"), logical(1))))
        }
      }
    }
    else err <- cops_lookup_error(rec)
  } else if (isTRUE(tryCatch(cops_site()$users_local_nss,
                             error = function(e) FALSE))) {
    rec <- cops_user_lookup_local(username)
    if (!cops_lookup_failed(rec)) err <- NULL
    else err <- cops_lookup_error(rec)
  }
  unix_src <- if (is.null(rec) || cops_lookup_failed(rec)) ""
              else cops_or_dash(rec$directory_source, "")

  ldap_ok <- FALSE
  ldap_rec <- NULL
  # Function-scope: the stale-fallback below reads `existing` even when
  # directory sync is disabled or the config call itself failed.
  existing <- NULL
  dcfg <- tryCatch(cops_directory_cfg(), error = function(e) NULL)
  if (!is.null(dcfg) && isTRUE(dcfg$enabled)) {
    existing <- cops_user_get(network_id = username)
    age_s <- suppressWarnings(as.numeric(difftime(
      Sys.time(),
      as.POSIXct(cops_or_dash(existing$synced_at, ""),
                 format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"),
      units = "secs")))
    # "Fresh" means recently synced AND complete — a cached profile that
    # is still missing directory fields must re-lookup LDAP, not keep
    # blank title/department/email until the TTL expires.
    complete <- !is.null(existing) &&
      any(vapply(c("title", "department", "email"),
                 function(f) nzchar(cops_or_dash(existing[[f]], "")),
                 logical(1)))
    fresh <- !is.null(existing) && !is.na(age_s) && complete &&
      age_s < dcfg$cache_ttl &&
      grepl(cops_or_dash(dcfg$provider, "cwru_ldap"),
            cops_or_dash(existing$directory_source, ""), fixed = TRUE)
    if (!fresh) {
      # Prefer the node's own LDAP reachability (agent directory-lookup)
      # when an asset is in scope; the management-host ldapsearch is the
      # fallback inside cops_directory_lookup.
      ldap_rec <- cops_directory_lookup(username, run_fn = ldap_fn,
                                        node = asset,
                                        fetch_fn = fetch_fn,
                                        web_fn = web_fn)
      ldap_ok <- !cops_lookup_failed(ldap_rec)
    } else {
      ldap_ok <- TRUE   # cached directory attributes still fresh
    }
  }
  if (ldap_ok && !is.null(ldap_rec)) {
    ldap_rec$enrich_only <- TRUE
    if (is.null(rec) || cops_lookup_failed(rec)) {
      rec <- ldap_rec                     # directory-only profile
      err <- NULL
    } else {
      rec <- cops_directory_enrich(rec, ldap_rec)
    }
  }
  if (is.null(rec) || cops_lookup_failed(rec)) {
    # Both live sources failed — fall back to the stored profile if one
    # exists (stale truth beats a hard failure for review workflows).
    if (!is.null(existing))
      return(list(ok = TRUE, stale = TRUE,
                  canonical_user_id = existing$canonical_user_id,
                  user = existing))
    return(list(ok = FALSE, error_code = err))
  }

  # Node-observed unix uid from agent telemetry fills the identity layer
  # when the agent's NSS user-lookup is not yet deployed — provenance
  # stays 'agent_telemetry', never masquerading as NSS.
  tel <- NULL
  tel_uid <- function(x) {
    v <- suppressWarnings(as.integer(x))
    if (!length(v) || is.na(v[1])) NULL else v[1]
  }
  if (is.null(tel_uid(rec$uid))) {
    tel <- cops_user_telemetry_identity(rec$network_id)
    if (!is.null(tel_uid(tel$uid))) rec$uid <- tel_uid(tel$uid)
  }

  cuid <- cops_user_upsert(rec)
  if (isTRUE(nzchar(cops_or_dash(cuid, "")))) {
    if (nzchar(unix_src) && grepl("nss", unix_src))
      cops_user_identity_link(
        cuid, unix_src,
        cluster = cops_or_dash(asset$cluster, ""), node = cops_or_dash(
          asset$hostname, asset$name %||% ""),
        uid = rec$uid, gid = rec$gid,
        groups = tryCatch(jsonlite::fromJSON(rec$groups_json),
                          error = function(e) character(0)))
    if (ldap_ok)
      cops_user_identity_link(cuid, cops_or_dash(
        dcfg$provider, "cwru_ldap"))
    if (!is.null(tel_uid(tel$uid)))
      cops_user_identity_link(cuid, "agent_telemetry",
                            node = tel$node, uid = tel_uid(tel$uid))
  }
  tryCatch(cops_audit_log("user.sync", actor = actor, target = username,
                          result = "ok"), error = function(e) NULL)
  list(ok = TRUE, canonical_user_id = cuid,
       user = cops_user_get(canonical_user_id = cuid))
}
