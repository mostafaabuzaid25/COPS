# =============================================================================
# directory_ldap.R — Read-only LDAP directory adapter (Phase 2).
#
# Server-side only: the management host queries the configured directory
# over LDAPS via the `ldapsearch` CLI.  Anonymous bind is tried first; a
# bound search runs only when both bind env vars are set (env names
# configurable via the site `directory:` block — the password travels
# on stdin, never argv).  Filters are RFC4515-escaped and results are
# restricted to the configured attribute allowlist.  No writes, no client
# connections, no bulk harvesting — one (uid=...) equality search per call.
# =============================================================================

#' Deployment-profile directory defaults.  The CWRU directory is the
#' compat profile for institutional_domain=case.edu only; any other
#' deployment gets empty defaults so a directory can never silently
#' target a foreign institution — configure `directory:` explicitly.
cops_directory_profile_defaults <- function() {
  dom <- tolower(tryCatch(
    cops_or_dash(cops_site()$institutional_domain, ""),
    error = function(e) ""))
  if (identical(dom, "case.edu"))
    return(list(provider = "cwru_ldap", host = "ldap.case.edu",
                base_dn = "ou=People,o=cwru.edu,o=isp",
                web_url = "https://webapps.case.edu/directory/lookup"))
  list(provider = "", host = "", base_dn = "", web_url = "")
}

#' Directory URI from the raw site block: ldaps:// for tls=ldaps,
#' ldap:// for tls=ldap/starttls (StartTLS upgrades the connection in
#' flight — the URI scheme stays ldap://).  An explicit `uri:` key in
#' the site block wins, so unusual deployments are still expressible.
.cops_ldap_uri <- function(cfg) {
  explicit <- cops_or_dash(cfg$uri, "")
  if (nzchar(explicit)) return(explicit)
  host <- cops_or_dash(cfg$host, cops_directory_profile_defaults()$host)
  if (!nzchar(host)) return("")
  port <- suppressWarnings(as.integer(cops_or_dash(cfg$port, 636L)))
  scheme <- if (identical(tolower(cops_or_dash(cfg$tls, "ldaps")),
                          "ldaps")) "ldaps" else "ldap"
  sprintf("%s://%s:%d", scheme, host, port)
}

#' Resolved directory configuration (site `directory:` block + env creds).
cops_directory_cfg <- function() {
  cfg <- tryCatch(cops_site()$directory, error = function(e) NULL)
  if (!is.list(cfg)) cfg <- list()
  dn_env <- cops_or_dash(cfg$bind_dn_env, "COPS_LDAP_BIND_DN")
  pw_env <- cops_or_dash(cfg$bind_password_env, "COPS_LDAP_BIND_PASSWORD")
  prof <- cops_directory_profile_defaults()
  host <- cops_or_dash(cfg$host, prof$host)
  base_dn <- cops_or_dash(cfg$base_dn, prof$base_dn)
  list(
    # A directory with no resolvable endpoint stays disabled — never
    # silently target a foreign institution's directory.
    enabled = isTRUE(cfg$enabled) && nzchar(host) && nzchar(base_dn),
    provider = cops_or_dash(cfg$provider, prof$provider),
    host = host,
    port = suppressWarnings(as.integer(cops_or_dash(cfg$port, 636L))),
    tls = tolower(cops_or_dash(cfg$tls, "ldaps")),
    # Single URI derivation for BOTH callers — the agent path used to
    # re-derive it from nonexistent cfg keys and silently queried
    # ldap://host:636 (plain LDAP on the LDAPS port) under tls=ldaps.
    uri = .cops_ldap_uri(cfg),
    base_dn = base_dn,
    bind_dn = Sys.getenv(dn_env, ""),
    bind_password = Sys.getenv(pw_env, ""),
    cache_ttl = suppressWarnings(as.integer(
      cops_or_dash(cfg$cache_ttl_seconds, 3600L))),
    timeout = suppressWarnings(as.integer(
      cops_or_dash(cfg$timeout_seconds, 5L))),
    attrs = unique(as.character(cfg$allowed_attributes %||% c(
      "uid", "cn", "displayName", "givenName", "sn",
      "mail", "title", "department", "ou"))),
    # Public people-directory scrape — fills fields LDAP lacks
    # (affiliation category, student department gaps).  No credentials;
    # the CAS-gated detail pages are never touched.  Profile-scoped:
    # without a resolvable URL this source is off, never pointed at a
    # foreign institution.
    web_url = cops_or_dash(cfg$web_lookup_url, prof$web_url),
    web_enabled = !isFALSE(cfg$web_enabled) && nzchar(
      cops_or_dash(cfg$web_lookup_url, prof$web_url)))
}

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
    # Byte-exact, no trailing newline: -y reads the file raw and a
    # writeLines-appended LF can become part of the password.
    writeBin(charToRaw(stdin), stdin_file)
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
  args <- c("-x", "-LLL", "-o", "nettimeout=3",
            "-H", cfg$uri, "-b", cfg$base_dn, "-s", "sub")
  # tls=starttls upgrades ldap:// in flight (-ZZ = required, matching
  # the documented ldapmodify flag) — protects bound-search creds where
  # only port 389 is reachable.
  if (identical(cfg$tls, "starttls")) args <- c(args, "-ZZ")
  args <- c(args, filter, attrs)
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

#' Directory lookup proxied through a protected node's agent — the
#' login nodes run ldapsearch locally, so the search works even where
#' the management host cannot reach the directory.  The agent does an
#' anonymous bind only; the configured bind credentials never leave the
#' management host.
cops_directory_lookup_agent <- function(asset, username,
                                        fetch_fn = NULL) {
  uname <- trimws(cops_or_dash(username, ""))
  if (!nzchar(uname) || !grepl("^[a-zA-Z0-9._-]{1,64}\\$?$", uname))
    return(cops_lookup_fail("invalid_username"))
  cfg <- cops_directory_cfg()
  if (!cfg$enabled) return(cops_lookup_fail("directory_disabled"))
  want <- intersect(cfg$attrs, c("uid", "cn", "displayName", "givenName",
                                 "sn", "mail", "title", "department", "ou"))
  path <- paste0(
    "/api/v1/agent/directory-lookup?username=",
    utils::URLencode(uname, reserved = TRUE),
    "&uri=", utils::URLencode(cfg$uri, reserved = TRUE),
    "&base=", utils::URLencode(cops_or_dash(cfg$base_dn, ""),
                              reserved = TRUE),
    "&attrs=", utils::URLencode(paste(want, collapse = ","),
                               reserved = TRUE))
  res <- cops_user_agent_get(asset, path, fetch_fn = fetch_fn,
                             timeout = 20L)
  if (!isTRUE(res$ok))
    return(cops_lookup_fail(cops_or_dash(res$error_code, "fetch_error")))
  data <- res$payload$data %||% res$payload %||% list()
  # Only a genuine directory-lookup response is trusted — an agent that
  # answers the route with any other record shape (e.g. an NSS record)
  # is a bad response, not a directory miss.
  if (!identical(cops_or_dash(data$source, ""), "node_ldap"))
    return(cops_lookup_fail("bad_response"))
  st <- cops_or_dash(data$status, "")
  if (st == "not_found") return(NULL)
  if (st != "ok" || is.null(data$user))
    return(cops_lookup_fail(if (nzchar(st)) st else "directory_error"))
  u <- data$user
  dept <- cops_or_dash(u$department, "")
  rec <- cops_user_identity_normalize(
    list(username = cops_or_dash(u$username, uname),
         display_name = cops_or_dash(u$display_name, uname),
         email = u$email,
         title = u$title,
         department = if (nzchar(dept)) dept else NULL),
    source = cops_or_dash(cfg$provider, "cwru_ldap"),
    node = cops_or_dash(asset, ""), cluster = "")
  rec$ldap_dn <- cops_or_dash(u$ldap_dn, "")
  if (!is.null(rec$email) && nzchar(cops_or_dash(rec$email, ""))) {
    rec$email_verified <- TRUE
    rec$email_source <- cops_or_dash(cfg$provider, "cwru_ldap")
  }
  rec
}

#' Public CWRU people-directory lookup — plain GET on the unauthenticated
#' `lookup` endpoint (the CAS-gated `moreinfo` pages are never fetched).
#' Returns a normalized rec or a cops_lookup_fail / NULL.  Result rows are
#' only trusted when the page reports exactly one match.
cops_directory_lookup_web <- function(username, get_fn = NULL,
                                      cfg = NULL) {
  uname <- trimws(cops_or_dash(username, ""))
  if (!nzchar(uname) || !grepl("^[a-zA-Z0-9._-]{1,64}\\$?$", uname))
    return(cops_lookup_fail("invalid_username"))
  cfg <- cfg %||% cops_directory_cfg()
  if (!isTRUE(cfg$web_enabled)) return(cops_lookup_fail("web_disabled"))
  url <- paste0(cfg$web_url, "?search_text=",
                utils::URLencode(uname, reserved = TRUE),
                "&category=all&search_method=regular")
  get <- get_fn %||% function(u, to) {
    bin <- Sys.which("curl")
    if (!nzchar(bin)) return(list(status = 1L, stdout = "",
                                  stderr = "no curl"))
    # The lookup endpoint rejects cookieless hits with "Invalid Search
    # Type" — a browser flow first touches the index to plant a session
    # cookie, then submits the form.  Same two-step here, jar in a
    # temp file, removed on exit.
    jar <- tempfile("cops_dirjar_")
    on.exit(unlink(jar), add = TRUE)
    idx <- sub("/lookup$", "/", u)
    tryCatch(system2(bin, c("-sS", "-m", "8", "-c", shQuote(jar), "-o",
                            "/dev/null", shQuote(idx))),
             error = function(e) NULL)
    out <- tryCatch(system2(
      bin, c("-sS", "-m", as.character(to), "--connect-timeout", "8",
             "-b", shQuote(jar), "-e", shQuote(idx), shQuote(u)),
      stdout = TRUE, stderr = TRUE), error = function(e)
        structure(conditionMessage(e), status = 1L))
    if (!is.null(attr(out, "status")))
      return(list(status = as.integer(attr(out, "status")),
                  stdout = "", stderr = paste(out, collapse = " ")))
    list(status = 0L, stdout = out, stderr = "")
  }
  r <- tryCatch(get(url, suppressWarnings(as.integer(cfg$timeout)) + 10L),
                error = function(e) list(status = 1L, stdout = "",
                                         stderr = conditionMessage(e)))
  if (r$status != 0 || !nzchar(cops_or_dash(r$stdout, "")))
    return(cops_lookup_fail("web_unreachable"))
  html <- paste(r$stdout, collapse = "\n")
  # Single-match guard — a name search that returns several people is
  # never authoritative for a netid-keyed profile.
  m <- regmatches(html, regexpr(
    "Displaying\\s+[0-9]+-[0-9]+\\s+of\\s+[0-9]+", html,
    perl = TRUE))
  if (!length(m) || !grepl("of\\s+1\\b", m[1]))
    return(cops_lookup_fail("not_found"))
  pick <- function(pat, group = 1L) {
    mm <- regmatches(html, regexec(pat, html, perl = TRUE))[[1]]
    if (length(mm) > group) mm[group + 1L] else ""
  }
  category <- toupper(pick("<th[^>]*colspan[^>]*>\\s*([A-Z]+)\\s*</th>"))
  email <- pick("mailto:([^\"&<>]+)")
  name <- pick("<td[^>]*>\\s*<b>([^<]+)</b>")
  # The cell immediately after the mailto cell carries the department.
  dm <- regmatches(html, regexec(
    "mailto:[^\"&<>]+[^<]*</a></td>\\s*<td[^>]*>(.*?)</td>",
    html, perl = TRUE))[[1]]
  dept <- if (length(dm) > 1L) dm[2] else ""
  dept <- trimws(gsub("&amp;", "&",
                      gsub("<[^>]+>|&nbsp;?", "", dept)))
  if (!nzchar(email)) return(cops_lookup_fail("not_found"))
  catmap <- c(STAFF = "Staff", STUDENT = "Student", FACULTY = "Faculty",
              EMERITI = "Emeritus")
  cat_title <- unname(catmap[category])
  if (length(cat_title) == 0 || is.na(cat_title)) cat_title <- NULL
  rec <- cops_user_identity_normalize(
    list(username = uname,
         display_name = if (nzchar(name)) name else uname,
         email = email,
         # Students have no HR title anywhere — their affiliation
         # category is the honest closest field for the profile card.
         title = cat_title,
         department = if (nzchar(dept)) dept else NULL),
    source = "cwru_directory", node = "", cluster = "")
  rec$email_verified <- TRUE
  rec$email_source <- "cwru_directory"
  rec$category <- tolower(category)
  rec
}

#' Fill still-empty directory fields from the public people directory.
#' Fill-only: never overwrites a value LDAP already supplied.
cops_directory_web_fill <- function(rec, username, cfg = NULL,
                                    get_fn = NULL) {
  # No point paying the web round-trip when the directory record is
  # already complete.
  if (!is.null(rec) && !cops_lookup_failed(rec) &&
      all(vapply(c("display_name", "email", "title", "department"),
                 function(f) nzchar(cops_or_dash(rec[[f]], "")),
                 logical(1))))
    return(rec)
  web <- tryCatch(cops_directory_lookup_web(username, get_fn = get_fn,
                                            cfg = cfg),
                  error = function(e) cops_lookup_fail("web_error"))
  if (is.null(web) || cops_lookup_failed(web)) return(rec)
  if (is.null(rec) || cops_lookup_failed(rec)) return(web)
  for (f in c("display_name", "email", "title", "department")) {
    if (!nzchar(cops_or_dash(rec[[f]], "")) &&
        nzchar(cops_or_dash(web[[f]], ""))) rec[[f]] <- web[[f]]
  }
  if (!isTRUE(rec$email_verified) && isTRUE(web$email_verified)) {
    rec$email_verified <- TRUE
    rec$email_source <- "cwru_directory"
  }
  if (nzchar(cops_or_dash(web$category, ""))) rec$category <- web$category
  rec
}

#' Look up one person by uid.  Returns a normalized identity record whose
#' directory fields carry `cwru_ldap` provenance; unix/slurm fields stay
#' empty — they belong to the node agent path.  When `node` is supplied
#' the search runs on that node via the agent API first (login-tier LDAP
#' reachability), falling back to the management-host ldapsearch.
cops_directory_lookup <- function(username, run_fn = NULL, node = NULL,
                                  fetch_fn = NULL, web_fn = NULL) {
  uname <- trimws(cops_or_dash(username, ""))
  if (!nzchar(uname) || !grepl("^[a-zA-Z0-9._-]{1,64}\\$?$", uname))
    return(cops_lookup_fail("invalid_username"))
  cfg <- cops_directory_cfg()
  if (!cfg$enabled) return(cops_lookup_fail("directory_disabled"))
  if (nzchar(cops_or_dash(node, ""))) {
    rec <- tryCatch(
      cops_directory_lookup_agent(node, uname, fetch_fn = fetch_fn),
      error = function(e) cops_lookup_fail("fetch_error"))
    # Node path is preferred but optional — only a definitive "found"
    # or "not_found" short-circuits; transport/provider failures still
    # fall through to the management-host ldapsearch below.
    if (is.null(rec)) return(NULL)
    if (!cops_lookup_failed(rec))
      return(cops_directory_web_fill(rec, uname, cfg = cfg, get_fn = web_fn))
  }
  want <- intersect(cfg$attrs, c("uid", "cn", "displayName", "givenName",
                                 "sn", "mail", "title", "department", "ou"))
  filter <- paste0("(uid=", cops_ldap_escape(uname), ")")
  res <- cops_ldap_search(filter, want, run_fn = run_fn)
  if (is.null(res) || cops_lookup_failed(res)) {
    # LDAP miss/outage — the public directory may still resolve the
    # person (name, mail, affiliation category).
    web <- cops_directory_web_fill(NULL, uname, cfg = cfg, get_fn = web_fn)
    if (!is.null(web) && !cops_lookup_failed(web)) return(web)
    if (is.null(res)) return(cops_lookup_fail("not_found"))
    return(cops_lookup_fail(cops_lookup_error(res)))
  }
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
  # Public directory fills whatever LDAP still lacks — notably the
  # affiliation category (Student/Staff) used as an honest title.
  cops_directory_web_fill(rec, uname, cfg = cfg, get_fn = web_fn)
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
