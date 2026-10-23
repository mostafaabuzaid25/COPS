# =============================================================================
# directory_ldap.R — Read-only CWRU LDAP directory adapter (Phase 2).
#
# Server-side only: the management host queries ldap.case.edu over LDAPS via
# the `ldapsearch` CLI.  Anonymous bind is tried first; a bound search runs
# only when both COPS_LDAP_BIND_DN / COPS_LDAP_BIND_PASSWORD are set (env
# names configurable via the site `directory:` block — the password travels
# on stdin, never argv).  Filters are RFC4515-escaped and results are
# restricted to the configured attribute allowlist.  No writes, no client
# connections, no bulk harvesting — one (uid=...) equality search per call.
# =============================================================================

#' Resolved directory configuration (site `directory:` block + env creds).
cops_directory_cfg <- function() {
  cfg <- tryCatch(cops_site()$directory, error = function(e) NULL)
  if (!is.list(cfg)) cfg <- list()
  dn_env <- cops_or_dash(cfg$bind_dn_env, "COPS_LDAP_BIND_DN")
  pw_env <- cops_or_dash(cfg$bind_password_env, "COPS_LDAP_BIND_PASSWORD")
  list(
    enabled = isTRUE(cfg$enabled),
    provider = cops_or_dash(cfg$provider, "cwru_ldap"),
    host = cops_or_dash(cfg$host, "ldap.case.edu"),
    port = suppressWarnings(as.integer(cops_or_dash(cfg$port, 636L))),
    tls = tolower(cops_or_dash(cfg$tls, "ldaps")),
    base_dn = cops_or_dash(cfg$base_dn, "ou=People,o=cwru.edu,o=isp"),
    bind_dn = Sys.getenv(dn_env, ""),
    bind_password = Sys.getenv(pw_env, ""),
    cache_ttl = suppressWarnings(as.integer(
      cops_or_dash(cfg$cache_ttl_seconds, 3600L))),
    timeout = suppressWarnings(as.integer(
      cops_or_dash(cfg$timeout_seconds, 5L))),
    attrs = unique(as.character(cfg$allowed_attributes %||% c(
      "uid", "cn", "displayName", "givenName", "sn",
      "mail", "title", "department", "ou"))))
}

cops_directory_enabled <- function() isTRUE(cops_directory_cfg()$enabled)

#' RFC4515 escaping for a literal assertion value.
cops_ldap_escape <- function(x) {
  x <- gsub("\\", "\\5c", x, fixed = TRUE)
  x <- gsub("*",  "\\2a", x, fixed = TRUE)
  x <- gsub("(",  "\\28", x, fixed = TRUE)
  x <- gsub(")",  "\\29", x, fixed = TRUE)
  # NUL cannot reach here — callers validate usernames before filtering.
  x
}

#' Parse ldapsearch -LLL output into a named list of attribute vectors.
#' Handles `attr: value`, `attr:: base64`, and line continuations.
cops_ldap_parse_ldif <- function(txt) {
  if (!nzchar(cops_or_dash(txt, ""))) return(NULL)
  raw <- strsplit(txt, "\n", fixed = TRUE)[[1]]
  out <- list(); dn <- ""
  last_attr <- NULL
  for (ln in raw) {
    if (startsWith(ln, " ") && !is.null(last_attr)) {
      out[[last_attr]][length(out[[last_attr]])] <-
        paste0(out[[last_attr]][length(out[[last_attr]])],
               substring(ln, 2))
      next
    }
    if (!grepl(":", ln, fixed = TRUE)) next
    if (grepl("^[^:]+:: ", ln)) {
      key <- sub("::.*$", "", ln)
      b64 <- sub("^[^:]+:: ", "", ln)
      val <- tryCatch(rawToChar(jsonlite::base64_dec(b64)),
                      error = function(e) b64)
    } else {
      key <- sub(":.*$", "", ln)
      val <- sub("^[^:]+:[ ]?", "", ln)
    }
    if (identical(key, "dn")) { dn <- val; next }
    out[[key]] <- c(out[[key]], val)
    last_attr <- key
  }
  if (!length(out) && !nzchar(dn)) return(NULL)
  out$dn <- dn
  out
}

#' processx runner for ldapsearch.  Dedicated rather than
#' cops_safe_process_run: LDAP filters legitimately contain () and other
#' shell metacharacters, which is safe here because processx execs without
#' a shell — args are never reparsed.  The bind password still never lands
#' on argv (stdin via -y /dev/stdin).
cops_ldap_run <- function(args, stdin = NULL, timeout = 5L) {
  cmd <- Sys.which("ldapsearch")
  if (!nzchar(cmd)) return(list(status = 1, stdout = "",
                                stderr = "ldapsearch not found"))
  if (any(vapply(args, function(a)
    grepl("[[:cntrl:]]", a, useBytes = TRUE), logical(1))))
    return(list(status = 1, stdout = "", stderr = "invalid argument"))
  stdin_file <- NULL
  if (is.character(stdin) && nzchar(stdin)) {
    stdin_file <- tempfile("cops-ldap-")
    on.exit(unlink(stdin_file), add = TRUE)
    writeLines(stdin, stdin_file, useBytes = TRUE)
  }
  tryCatch({
    res <- processx::run(cmd, args, timeout = timeout,
                         error_on_status = FALSE, cleanup_tree = TRUE,
                         stdin = stdin_file)
    list(status = res$status, stdout = res$stdout, stderr = res$stderr)
  }, error = function(e) list(status = 1, stdout = "",
                              stderr = conditionMessage(e)))
}

#' One directory read.  Returns parsed attribute list or lookup-fail.
#' `run_fn` is the test seam (receives args, stdin, timeout).
cops_ldap_search <- function(filter, attrs, run_fn = NULL) {
  cfg <- cops_directory_cfg()
  if (!cfg$enabled) return(cops_lookup_fail("directory_disabled"))
  url <- if (identical(cfg$tls, "ldaps"))
    sprintf("ldaps://%s:%d", cfg$host, cfg$port)
  else sprintf("ldap://%s:%d", cfg$host, cfg$port)
  args <- c("-x", "-LLL", "-o", "nettimeout=3",
            "-H", url, "-b", cfg$base_dn, "-s", "sub",
            filter, attrs)
  stdin <- NULL
  if (nzchar(cfg$bind_dn) && nzchar(cfg$bind_password)) {
    args <- c(args, "-D", cfg$bind_dn, "-y", "/dev/stdin")
    stdin <- cfg$bind_password
  }
  run <- run_fn %||% function(a, si, to) cops_ldap_run(a, si, to)
  r <- tryCatch(run(args, stdin, cfg$timeout),
                error = function(e) list(status = 1, stdout = "",
                                         stderr = conditionMessage(e)))
  if (r$status != 0) {
    msg <- tolower(cops_or_dash(r$stderr, ""))
    code <- if (grepl("can.t contact|connection|timed out|timeout", msg))
      "directory_unreachable" else "directory_error"
    return(cops_lookup_fail(code))
  }
  cops_ldap_parse_ldif(r$stdout)
}

#' Look up one person by uid.  Returns a normalized identity record whose
#' directory fields carry `cwru_ldap` provenance; unix/slurm fields stay
#' empty — they belong to the node agent path.
cops_directory_lookup <- function(username, run_fn = NULL) {
  uname <- trimws(cops_or_dash(username, ""))
  if (!nzchar(uname) || !grepl("^[a-zA-Z0-9._-]{1,64}\\$?$", uname))
    return(cops_lookup_fail("invalid_username"))
  cfg <- cops_directory_cfg()
  if (!cfg$enabled) return(cops_lookup_fail("directory_disabled"))
  want <- intersect(cfg$attrs, c("uid", "cn", "displayName", "givenName",
                                 "sn", "mail", "title", "department", "ou"))
  filter <- paste0("(uid=", cops_ldap_escape(uname), ")")
  res <- cops_ldap_search(filter, want, run_fn = run_fn)
  if (is.null(res)) return(cops_lookup_fail("not_found"))
  if (cops_lookup_failed(res))
    return(cops_lookup_fail(cops_lookup_error(res)))
  pick <- function(...) {
    for (k in c(...)) {
      v <- res[[k]]
      if (length(v) && nzchar(v[1])) return(v[1])
    }
    NULL
  }
  dept <- pick("department", "ou")
  rec <- cops_user_identity_normalize(
    list(username = pick("uid") %||% uname,
         display_name = pick("displayName", "cn") %||% uname,
         email = pick("mail"),
         title = pick("title"),
         department = dept),
    source = cops_or_dash(cfg$provider, "cwru_ldap"),
    node = "", cluster = "")
  # A directory-provided mail attribute is institutionally verified — never
  # guessed — so it earns email_verified with its source recorded.
  if (!is.null(rec$email) && nzchar(cops_or_dash(rec$email, ""))) {
    rec$email_verified <- TRUE
    rec$email_source <- cops_or_dash(cfg$provider, "cwru_ldap")
  }
  rec$ldap_dn <- res$dn %||% ""
  rec
}

#' Merge directory attributes into an existing identity record — fills only
#' fields the unix/NSS source does not carry, preserving provenance notes.
cops_directory_enrich <- function(rec, ldap_rec) {
  if (is.null(rec) || is.null(ldap_rec)) return(rec)
  fill <- function(a, b) {
    if (is.null(a) || !nzchar(cops_or_dash(a, ""))) b else a
  }
  rec$display_name <- fill(rec$display_name, ldap_rec$display_name)
  rec$email <- fill(rec$email, ldap_rec$email)
  if (!is.null(ldap_rec$email) && nzchar(cops_or_dash(ldap_rec$email, ""))) {
    rec$email_verified <- TRUE
    rec$email_source <- cops_or_dash(ldap_rec$directory_source, "cwru_ldap")
  }
  rec$title <- fill(rec$title, ldap_rec$title)
  rec$department <- fill(rec$department, ldap_rec$department)
  rec$directory_source <- paste(unique(c(
    cops_or_dash(rec$directory_source, ""),
    cops_or_dash(ldap_rec$directory_source, ""))), collapse = "+")
  rec
}
