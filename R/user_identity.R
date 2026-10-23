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

#' Normalize an NSS record into the canonical registry shape.
cops_user_identity_normalize <- function(rec, source = "", node = "",
                                         cluster = "") {
  groups <- rec$groups %||% character(0)
  clusters <- unique(c(cluster[nzchar(cluster)],
                       cops_or_dash(rec$cluster, "")))
  list(
    network_id = cops_or_dash(rec$username, ""),
    display_name = cops_or_dash(rec$display_name, rec$username %||% ""),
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

#' Resolve a user and upsert into the canonical registry.  Identity data
#' is fetched only through the read-only agent user-lookup API on the
#' protected node — the management host's own NSS is used solely when the
#' deployment explicitly opts in via COPS_USERS_LOCAL_NSS (dev/test only).
cops_user_sync <- function(username, asset = NULL, fetch_fn = NULL,
                           actor = NULL) {
  rec <- if (!is.null(asset)) {
    cops_user_lookup_agent(asset, username, fetch_fn = fetch_fn)
  } else if (isTRUE(tryCatch(cops_site()$users_local_nss,
                             error = function(e) FALSE))) {
    cops_user_lookup_local(username)
  } else {
    cops_lookup_fail("agent_required")
  }
  if (cops_lookup_failed(rec))
    return(list(ok = FALSE, error_code = cops_lookup_error(rec)))
  cuid <- cops_user_upsert(rec)
  tryCatch(cops_audit_log("user.sync", actor = actor, target = username,
                          result = "ok"), error = function(e) NULL)
  list(ok = TRUE, canonical_user_id = cuid,
       user = cops_user_get(canonical_user_id = cuid))
}
