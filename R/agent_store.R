# R/agent_store.R — Agent Registry service layer.
#
# Heartbeat intake, enrollment tokens, fleet listing, update job queue and
# release registry on top of the identity_registry store.  All functions are
# transport-agnostic: bin/cops-api supplies the HTTP body, services supply
# permission checks.

if (!exists("%||%")) `%||%` <- function(a, b) if (is.null(a)) b else a

# ---------------------------------------------------------------------------
# Enrollment tokens (one-time, hashed at rest)
# ---------------------------------------------------------------------------

#' Create an enrollment token.  The raw token is returned once and only its
#' SHA-256 is stored.  `max_uses` = 1 keeps the classic one-time semantics;
#' >1 mints a bulk token for parallel installs (still TTL-bound).
cops_agent_enroll_token_create <- function(profile = "auto",
                                           created_by = "",
                                           ttl_sec = 86400L,
                                           note = "",
                                           max_uses = 1L,
                                           bootstrap_job = "") {
  max_uses <- suppressWarnings(as.integer(max_uses))
  if (is.na(max_uses) || max_uses < 0L) max_uses <- 0L  # 0 = unlimited until expiry
  # CSPRNG: 192 bits of sodium randomness — never runif()/time/PID, whose
  # outputs are guessable to anyone who can observe the process.
  raw <- paste0("enr-", sodium::bin2hex(sodium::random(24)))
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  now <- as.numeric(Sys.time())
  cops_registry_exec(con,
    "INSERT INTO enrollment_tokens
       (token_hash, profile, created_by, created_at, expires_at, note,
        max_uses, use_count, bootstrap_job)
     VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)",
    list(cops_registry_sha256(raw), profile, created_by,
         format(as.POSIXct(now, origin = "1970-01-01", tz = "UTC"),
                "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
         format(as.POSIXct(now + ttl_sec, origin = "1970-01-01", tz = "UTC"),
                "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
         note, max_uses,
         if (nzchar(bootstrap_job %||% "")) bootstrap_job else NA_character_))
  list(token = raw, profile = profile, expires_in = ttl_sec,
       max_uses = max_uses,
       ca_cert = cops_agent_ca_pem(),
       ca_fingerprint = cops_agent_ca_fingerprint())
}

#' Client-usable management edge for user-facing commands.
#' 0.0.0.0/:: are bind addresses, never client destinations — fall back to
#' an explicit placeholder rather than render an unusable URL.
cops_agent_edge_display <- function() {
  edge <- tryCatch(cops_mgmt_edge(), error = function(e) "")
  edge <- trimws(cops_or_dash(edge, ""))
  if (!nzchar(edge) || grepl("(^|//)(0\\.0\\.0\\.0|\\[?::\\]?):", edge))
    return("https://<COPS-MGMT>:3836")
  sub("/+$", "", edge)
}


#' Deployable install version: the newest wheel actually present in the
#' package index that the release gate accepts.  A registered AVAILABLE
#' release whose wheel was never published is NOT installable and must
#' never pin a generated command — the registry records intent, the index
#' records fact.  "" when nothing deployable exists.
cops_agent_install_version <- function() {
  pkg_dir <- file.path(
    Sys.getenv("COPS_AGENT_REPO_DIR", "/var/lib/cops/agent-repo"),
    "pypi", "packages")
  whl <- basename(Sys.glob(file.path(pkg_dir, "cops_agent-*.whl")))
  vers <- sub("^cops_agent-([^-]+)-.*$", "\\1", whl)
  vers <- vers[grepl("^[0-9]", vers)]
  if (!length(vers)) return("")
  vers <- vers[order(numeric_version(sub("\\.dev(\\d+)$", ".0.\\1", vers)),
                     decreasing = TRUE)]
  for (v in vers) {
    gate <- tryCatch(cops_agent_release_available(v),
                     error = function(e) NULL)
    if (isTRUE(gate$ok)) return(v)
  }
  ""
}

cops_agent_bootstrap_lines <- function(repo_key = "<REPO-KEY>",
                                       enr_token = "<ENR-TOKEN>",
                                       role = "<ROLE>") {
  edge <- cops_agent_edge_display()
  allow_http <- identical(as.character(tryCatch(
    cops_site()$agent_edge_allow_http, error = function(e) "")), "1") ||
    identical(Sys.getenv("COPS_AGENT_EDGE_ALLOW_HTTP", ""), "1")
  fp <- tryCatch(cops_agent_ca_fingerprint(), error = function(e) "")
  fp <- if (nzchar(fp)) fp else "<CA-SHA256-FROM-AGENT-MANAGEMENT>"
  pin <- cops_agent_install_version()
  pin_flag <- if (nzchar(pin)) sprintf("--version %s ", pin) else ""
  pin_note <- if (nzchar(pin))
    sprintf("# (pinned to the newest AVAILABLE release: %s)\n", pin) else ""
  out <- paste0(
"# === FRESH NODE — primary installation path ===\n",
"# Run on the target node as root.  repo-* = package index only;\n",
"# enr-* = enrollment only.\n\n",
"# A trusted CA is required first.  Copy the agent CA onto the node\n",
"# (scp/known media) or use the fingerprint path below, then:\n",
pin_note,
sprintf(paste0("curl --cacert /tmp/cops-agent-ca.crt -fsSL %s/install.sh ",
               "| sudo bash -s -- --ca /tmp/cops-agent-ca.crt %s",
               "'%s' '%s' %s\n\n"),
        edge, pin_flag, repo_key, enr_token, role),
"# === MIGRATION — legacy RPM-era nodes only ===\n",
"# (identity + CA already staged on the node; needs neither key nor\n",
"# token.  Never part of a fresh-node install.)\n",
sprintf(paste0("curl --cacert /etc/cops-agent/ca.crt -fsSL %s/install.sh ",
               "| sudo bash -s -- --migrate\n\n"),
        edge))
  if (allow_http) {
    edge_http <- sub("^https://", "http://", edge)
    out <- paste0(out, sprintf(paste0(
"# Fingerprint-pinned bootstrap (edge plaintext public bootstrap is ON):\n",
"# CA bytes are fetched unauthenticated but trusted ONLY after the\n",
"# SHA-256 fingerprint matches — no credentials are sent before then.\n",
"curl -fsSL %s/api/v1/agents/ca -o /tmp/cops-agent-ca.crt\n",
"openssl x509 -in /tmp/cops-agent-ca.crt -noout -fingerprint -sha256\n",
"#   ^ must equal: %s\n",
"curl --cacert /tmp/cops-agent-ca.crt -fsSL %s/install.sh ",
"| sudo bash -s -- --ca /tmp/cops-agent-ca.crt '%s' '%s' %s\n"),
      edge_http, fp, edge, repo_key, enr_token, role))
  } else {
    out <- paste0(out,
"# This edge has plaintext public bootstrap DISABLED\n",
"# (COPS_AGENT_EDGE_ALLOW_HTTP=0) — a fresh node must receive\n",
"# cops-agent-ca.crt through a trusted out-of-band path; there is no\n",
"# unauthenticated download command.\n")
  }
  out
}

#' The agent CA certificate as a PEM string ("" when the CA does not exist).
cops_agent_ca_pem <- function() {
  p <- cops_agent_ca_paths()
  if (!file.exists(p$ca_crt)) return("")
  paste(readLines(p$ca_crt, warn = FALSE), collapse = "\n")
}

#' SHA256 fingerprint of the agent CA cert ("" when unavailable).
cops_agent_ca_fingerprint <- function() {
  p <- cops_agent_ca_paths()
  if (!file.exists(p$ca_crt)) return("")
  res <- exec_local_bash(sprintf(
    "openssl x509 -in %s -noout -fingerprint -sha256", shQuote(p$ca_crt)))
  sub("^.*=", "", trimws(res$stdout %||% ""))
}

#' Renew an enrollment token in place: pushes expires_at forward by
#' `ttl_sec` and resets use_count so the same token string keeps working.
#' Returns TRUE when the token existed.
cops_agent_enroll_token_renew <- function(token, ttl_sec = 86400L) {
  if (!nzchar(token %||% "")) return(FALSE)
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  exp <- format(as.POSIXct(as.numeric(Sys.time()) + ttl_sec,
                           origin = "1970-01-01", tz = "UTC"),
                "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  n <- cops_registry_exec(con,
    "UPDATE enrollment_tokens SET expires_at = ?, use_count = 0,
       used_at = NULL WHERE token_hash = ?",
    list(exp, cops_registry_sha256(token)))
  isTRUE(n > 0)
}

#' Consume an enrollment token ATOMICALLY.  One conditional UPDATE takes
#' the use — two concurrent consumers of a one-use token cannot both win
#' because the WHERE clause re-checks use_count/max_uses/expiry inside the
#' same statement that increments it.  Returns the token row (or NULL when
#' invalid/exhausted/expired).
cops_agent_enroll_token_consume <- function(token) {
  if (!nzchar(token %||% "")) return(NULL)
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  hash <- cops_registry_sha256(token)
  now <- cops_registry_now()
  # Single-statement conditional claim.  use_count is bumped only when the
  # token is unexpired and has uses left; used_at stamps the moment the
  # token became fully spent.  SQLITE_BUSY peers are absorbed by
  # busy_timeout; a loser simply gets n=0.
  n <- cops_registry_exec(con,
    "UPDATE enrollment_tokens
        SET use_count = COALESCE(use_count, 0) + 1,
            used_at = CASE
              WHEN COALESCE(max_uses, 1) > 0
               AND COALESCE(use_count, 0) + 1 >= COALESCE(max_uses, 1)
              THEN ? ELSE used_at END
      WHERE token_hash = ?
        AND (expires_at IS NULL OR expires_at = '' OR expires_at > ?)
        AND (used_at IS NULL OR used_at = '')
        AND (COALESCE(max_uses, 1) <= 0
             OR COALESCE(use_count, 0) < COALESCE(max_uses, 1))",
    list(now, hash, now))
  if (!isTRUE(n > 0)) return(NULL)
  df <- cops_registry_query(con,
    "SELECT * FROM enrollment_tokens WHERE token_hash = ?", list(hash))
  if (nrow(df) == 0L) return(NULL)
  as.list(df[1L, ])
}

# ---------------------------------------------------------------------------
# Repository keys — long-lived shared credentials minted in Agent
# Management.  A repo key unlocks the pip package index ONLY — it carries
# no enrollment or certificate authority (enrollment needs enr-*).
# ---------------------------------------------------------------------------

#' Mint a repo key.  Raw key returned once; only the hash is stored.
cops_repo_key_create <- function(note = "", created_by = "",
                                 ttl_sec = 0L) {
  raw <- paste0("repo-", sodium::bin2hex(sodium::random(24)))
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  now <- as.numeric(Sys.time())
  ttl_sec <- suppressWarnings(as.numeric(ttl_sec))
  exp <- if (is.na(ttl_sec) || ttl_sec <= 0) NA_character_ else
    format(as.POSIXct(now + ttl_sec, origin = "1970-01-01", tz = "UTC"),
           "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cops_registry_exec(con,
    "INSERT INTO repo_keys (key_hash, note, created_by, created_at,
       expires_at, revoked) VALUES (?, ?, ?, ?, ?, 0)",
    list(cops_registry_sha256(raw), note, created_by,
         format(as.POSIXct(now, origin = "1970-01-01", tz = "UTC"),
                "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
         exp))
  list(key = raw, expires_at = exp, note = note)
}

#' Is this repo key currently valid (exists, not revoked, not expired)?
cops_repo_key_valid <- function(key, con = NULL) {
  if (!nzchar(key %||% "")) return(FALSE)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(con,
    "SELECT expires_at, revoked FROM repo_keys WHERE key_hash = ?",
    list(cops_registry_sha256(key)))
  if (!nrow(df)) return(FALSE)
  if (isTRUE(as.integer(df$revoked[1]) == 1L)) return(FALSE)
  exp <- as.POSIXct(df$expires_at[1], format = "%Y-%m-%dT%H:%M:%SZ",
                    tz = "UTC")
  if (!is.na(exp) && Sys.time() > exp) return(FALSE)
  TRUE
}

cops_repo_key_list <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(con,
    "SELECT key_hash, note, created_by, created_at, expires_at, revoked
     FROM repo_keys ORDER BY created_at DESC")
  df$key_prefix <- paste0(substr(df$key_hash, 1L, 12L), "…")
  df[, c("key_prefix", "note", "created_by", "created_at",
         "expires_at", "revoked"), drop = FALSE]
}

cops_repo_key_revoke <- function(key) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  n <- cops_registry_exec(con,
    "UPDATE repo_keys SET revoked = 1 WHERE key_hash = ?",
    list(cops_registry_sha256(key)))
  isTRUE(n > 0)
}

# ---------------------------------------------------------------------------
# Enrollment — sign the agent CSR with the COPS CA
# ---------------------------------------------------------------------------

cops_agent_ca_paths <- function() {
  base <- Sys.getenv("COPS_AGENT_CA_DIR",
                     if (exists("cops_site")) cops_site()$agent_ca_dir
                     else "/etc/cops-hpc-ops/agent-ca")
  list(ca_key = file.path(base, "ca.key"), ca_crt = file.path(base, "ca.crt"))
}

#' Ensure a COPS agent CA exists (self-signed, RSA-3072).  Returns paths.
cops_agent_ca_ensure <- function(days = 3650L) {
  p <- cops_agent_ca_paths()
  if (file.exists(p$ca_key) && file.exists(p$ca_crt)) return(p)
  dir.create(dirname(p$ca_key), recursive = TRUE, showWarnings = FALSE,
             mode = "0700")
  res <- exec_local_bash(sprintf(
    paste0("openssl req -x509 -newkey rsa:3072 -nodes -days %d ",
           "-keyout %s -out %s -subj '/CN=COPS Agent CA/O=COPS' ",
           "&& chmod 600 %s"),
    as.integer(days), shQuote(p$ca_key), shQuote(p$ca_crt),
    shQuote(p$ca_key)))
  if (res$status != 0L) return(NULL)
  p
}

#' Sign an agent CSR -> list(certificate, serial, expiry).
cops_agent_sign_csr <- function(csr_pem, days = 730L) {
  ca <- cops_agent_ca_ensure()
  if (is.null(ca)) return(NULL)
  dir <- tempfile("cops-enroll-")
  dir.create(dir, mode = "0700")
  on.exit(unlink(dir, recursive = TRUE), add = TRUE)
  csr <- file.path(dir, "agent.csr")
  crt <- file.path(dir, "agent.crt")
  ext <- file.path(dir, "agent.ext")
  writeLines(csr_pem, csr)
  # openssl x509 -req does NOT copy CSR extensions — carry requested SANs
  # (hostname/fqdn routes) into the signed cert via an extfile, else the
  # cert only verifies for the CN and management calls fail hostname checks.
  ext_cmd <- paste0(
    "san=$(openssl req -in %s -noout -text | ",
    "grep -A1 'Subject Alternative Name' | tail -1 | ",
    "tr -d ' ' | tr ',' '\\n' | grep -E '^(DNS|IPAddress):' | ",
    "sed 's/^IPAddress:/IP:/' | paste -sd, -); ",
    "printf '[v3_req]\\n' > %s; ",
    "[ -n \"$san\" ] && printf 'subjectAltName=%%s\\n' \"$san\" >> %s || true")
  res <- exec_local_bash(sprintf(
    paste0(ext_cmd, " && ",
           "openssl x509 -req -in %s -CA %s -CAkey %s -CAcreateserial ",
           "-out %s -days %d -sha256 -extfile %s -extensions v3_req && ",
           "openssl x509 -in %s -noout -serial -enddate -fingerprint -sha256"),
    shQuote(csr), shQuote(ext), shQuote(ext),
    shQuote(csr), shQuote(ca$ca_crt), shQuote(ca$ca_key),
    shQuote(crt), as.integer(days), shQuote(ext), shQuote(crt)))
  if (res$status != 0L || !file.exists(crt)) return(NULL)
  cert <- paste(readLines(crt, warn = FALSE), collapse = "\n")
  # res$stdout is a single string; split before matching line-anchored fields
  # (openssl x509 -req also emits "subject=..." lines on stdout).
  info <- unlist(strsplit(res$stdout %||% "", "\n", fixed = TRUE))
  serial <- sub("^serial=", "", grep("^serial=", info, value = TRUE)[1L] %||% "")
  enddate <- sub("^notAfter=", "",
                 grep("^notAfter=", info, value = TRUE)[1L] %||% "")
  # sha256 fingerprint of the issued cert, normalized to the registry's
  # "sha256:<hex>" form (openssl prints colon-separated uppercase) — the
  # heartbeat reverse-binding resolves the TLS peer through this value.
  fp_raw <- sub("^.*Fingerprint=", "",
                grep("Fingerprint=", info, value = TRUE)[1L] %||% "")
  fingerprint <- if (nzchar(fp_raw))
    paste0("sha256:", tolower(gsub(":", "", fp_raw, fixed = TRUE))) else ""
  expiry <- tryCatch({
    format(as.POSIXct(strptime(enddate, "%b %d %H:%M:%S %Y", tz = "UTC")),
           "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  }, error = function(e) enddate)
  list(certificate = cert, serial = serial, expiry = expiry,
       fingerprint = fingerprint,
       ca_certificate = paste(readLines(ca$ca_crt, warn = FALSE),
                              collapse = "\n"))
}

# ---------------------------------------------------------------------------
# Management CA — a SEPARATE trust root from the agent CA.
#
# Agent certificates prove *node identity*; the management certificate proves
# *operator authority*.  Keeping them under different issuers is what lets
# cops-updater distinguish "an enrolled node" from "the COPS management
# backend" — before this split, any enrolled agent cert could drive
# host.reboot on any other node.
# ---------------------------------------------------------------------------

cops_mgmt_ca_paths <- function() {
  base <- Sys.getenv("COPS_MGMT_CA_DIR",
                     if (exists("cops_site")) cops_site()$mgmt_ca_dir
                     else "/etc/cops-hpc-ops/mgmt-ca")
  list(ca_key = file.path(base, "ca.key"), ca_crt = file.path(base, "ca.crt"))
}

#' Ensure the COPS management CA exists (self-signed, RSA-3072).
cops_mgmt_ca_ensure <- function(days = 3650L) {
  p <- cops_mgmt_ca_paths()
  if (file.exists(p$ca_key) && file.exists(p$ca_crt)) return(p)
  dir.create(dirname(p$ca_key), recursive = TRUE, showWarnings = FALSE,
             mode = "0700")
  res <- exec_local_bash(sprintf(
    paste0("openssl req -x509 -newkey rsa:3072 -nodes -days %d ",
           "-keyout %s -out %s -subj '/CN=COPS Management CA/O=COPS' ",
           "&& chmod 600 %s"),
    as.integer(days), shQuote(p$ca_key), shQuote(p$ca_crt),
    shQuote(p$ca_key)))
  if (res$status != 0L) return(NULL)
  p
}

#' Public PEM of the management CA — distributed to nodes via the
#' enrollment reply and GET /api/v1/agents/mgmt-ca so cops-updater can
#' verify management-role certificates.
cops_mgmt_ca_pem <- function() {
  p <- cops_mgmt_ca_paths()
  if (!file.exists(p$ca_crt)) return(NULL)
  paste(readLines(p$ca_crt, warn = FALSE), collapse = "\n")
}

#' Sign a CSR under the management CA.
cops_mgmt_sign_csr <- function(csr_pem, days = 730L) {
  ca <- cops_mgmt_ca_ensure()
  if (is.null(ca)) return(NULL)
  dir <- tempfile("cops-mgmt-sign-")
  dir.create(dir, mode = "0700")
  on.exit(unlink(dir, recursive = TRUE), add = TRUE)
  csr <- file.path(dir, "mgmt.csr")
  crt <- file.path(dir, "mgmt.crt")
  ext <- file.path(dir, "mgmt.ext")
  writeLines(csr_pem, csr)
  writeLines(c("[v3_req]", "extendedKeyUsage=clientAuth"), ext)
  res <- exec_local_bash(sprintf(
    paste0("openssl x509 -req -in %s -CA %s -CAkey %s -CAcreateserial ",
           "-out %s -days %d -sha256 -extfile %s -extensions v3_req && ",
           "openssl x509 -in %s -noout -serial -enddate"),
    shQuote(csr), shQuote(ca$ca_crt), shQuote(ca$ca_key),
    shQuote(crt), as.integer(days), shQuote(ext), shQuote(crt)))
  if (res$status != 0L || !file.exists(crt)) return(NULL)
  cert <- paste(readLines(crt, warn = FALSE), collapse = "\n")
  info <- unlist(strsplit(res$stdout %||% "", "\n", fixed = TRUE))
  serial <- sub("^serial=", "", grep("^serial=", info, value = TRUE)[1L] %||% "")
  enddate <- sub("^notAfter=", "",
                 grep("^notAfter=", info, value = TRUE)[1L] %||% "")
  expiry <- tryCatch({
    format(as.POSIXct(strptime(enddate, "%b %d %H:%M:%S %Y", tz = "UTC")),
           "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  }, error = function(e) enddate)
  list(certificate = cert, serial = serial, expiry = expiry)
}

#' COPS management client identity for mTLS agent actions.
#'
#' Enrolled agents authenticate management POSTs (update/reboot/shutdown/VM)
#' by TLS peer certificate — there is no agent-side token.  This lazily
#' issues a client cert (CN=cops-mgmt) signed by the MANAGEMENT CA (separate
#' from the agent CA) and returns list(cert=, key=) file paths, or NULL
#' when the CA cannot be created.  cops-updater classifies the peer by
#' issuer CN, so a management cert must never chain to the agent CA.
cops_agent_mgmt_identity <- function(days = 730L) {
  ca <- cops_mgmt_ca_ensure()
  if (is.null(ca)) return(NULL)
  base <- dirname(ca$ca_crt)
  key <- file.path(base, "cops-mgmt.key")
  crt <- file.path(base, "cops-mgmt.crt")
  if (file.exists(key) && file.exists(crt)) {
    return(list(cert = crt, key = key))
  }
  dir.create(base, recursive = TRUE, showWarnings = FALSE, mode = "0700")
  dir <- tempfile("cops-mgmt-")
  dir.create(dir, mode = "0700")
  on.exit(unlink(dir, recursive = TRUE), add = TRUE)
  csr <- file.path(dir, "cops-mgmt.csr")
  res <- exec_local_bash(sprintf(
    paste0("openssl req -new -newkey rsa:2048 -nodes ",
           "-keyout %s -out %s -subj '/CN=cops-mgmt/O=COPS' && chmod 600 %s"),
    shQuote(key), shQuote(csr), shQuote(key)))
  if (res$status != 0L || !file.exists(key)) return(NULL)
  signed <- cops_mgmt_sign_csr(paste(readLines(csr, warn = FALSE),
                                     collapse = "\n"), days = days)
  if (is.null(signed)) return(NULL)
  writeLines(signed$certificate, crt)
  Sys.chmod(crt, mode = "0644")
  list(cert = crt, key = key)
}

#' Inventory-driven profile detection.  Given candidate names for an
#' enrolling host, consult EXPLICIT facts only: the cluster config's
#' head_node (operator-configured scheduler fact) and the operator-
#' assigned physical profile — on `assets.profile` in the registry
#' (schema v15), falling back to the `profile` column of a legacy
#' 8-column racks.csv.  Returns a profile string or NULL — the caller
#' keeps the reported/generic profile.  There is deliberately NO
#' hostname-pattern inference:
#' gpu*/login/head/stor*/dtn/oob/mgmt prefixes are naming conventions,
#' not facts (RULE.md — identity comes from real sources only).
cops_agent_inventory_profile <- function(names) {
  names <- unique(tolower(sub("\\..*$", "", cops_registry_str(names))))
  names <- names[!is.na(names) & nzchar(names)]
  if (!length(names)) return(NULL)
  cfg_dir <- Sys.getenv("COPS_CONFIG_DIR",
                        if (exists("cops_site")) cops_site()$config_dir
                        else file.path(getwd(), "config"))
  read_json <- function(f) tryCatch(
    jsonlite::fromJSON(file.path(cfg_dir, f), simplifyVector = FALSE),
    error = function(e) NULL)
  cl <- read_json("clusters.json")
  heads <- tolower(vapply(cl$clusters %||% list(),
                          function(c) as.character(c$head_node %||% ""),
                          character(1)))
  if (any(names %in% heads)) return("cluster-head")
  # Operator-assigned physical profile.  The profile lives on the asset
  # (assets.profile); the racks.csv export carries no profile column.
  # Resolve candidate names against the registry first —
  # canonical/os/inventory names and active aliases (exact, case-folded).
  reg_profile <- tryCatch({
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    found <- NULL
    for (nm in names) {
      assets <- list()
      for (fld in c("canonical_hostname", "os_hostname",
                    "inventory_name")) {
        assets <- cops_registry_find_asset(fld, nm, con) %||% list()
        if (length(assets)) break
      }
      if (!length(assets)) {
        hit <- cops_registry_alias_lookup(nm, con)
        if (!is.null(hit)) {
          a <- tryCatch(cops_registry_get_asset(hit$asset_id, con),
                        error = function(e) NULL)
          if (!is.null(a)) assets <- list(a)
        }
      }
      for (a in assets) {
        p <- cops_profile_normalize(cops_registry_str(a$profile))
        if (nzchar(p) && !identical(p, "unknown")) { found <- p; break }
      }
      if (!is.null(found)) break
    }
    found
  }, error = function(e) NULL)
  if (!is.null(reg_profile)) return(reg_profile)
  # Legacy fallback: a pre-migration 8-column racks.csv may still carry
  # an operator-assigned `profile` column.
  rack_path <- file.path(cfg_dir, "racks.csv")
  if (file.exists(rack_path)) {
    inv <- tryCatch(read.csv(rack_path, stringsAsFactors = FALSE,
                             comment.char = "#"),
                    error = function(e) NULL)
    if (is.data.frame(inv) && all(c("hostname", "profile") %in% names(inv))) {
      m <- match(names, tolower(cops_registry_str(inv$hostname)))
      hit <- which(!is.na(m))
      if (length(hit)) {
        prof <- cops_profile_normalize(inv$profile[m[hit[1L]]])
        if (nzchar(prof) && !identical(prof, "unknown")) return(prof)
      }
    }
  }
  NULL
}

#' Enroll an agent: validate credential, sign CSR, register asset.
#' The ONLY accepted credential is an enrollment token (one-time or
#' bounded-use, TTL-bound, hashed at rest).  A package repo key is never
#' accepted here — it unlocks the pip index and carries no enrollment,
#' asset-binding, or certificate authority.  Migration fails closed: a
#' credential presented on the wrong channel is simply invalid.
cops_agent_enroll <- function(token, csr, profile = "", hostname = "",
                              fqdn = "", agent_version = "",
                              detected_profile = "", detection_evidence = NULL,
                              detection_confidence = "", operational_role = "",
                              network_facts = NULL, profile_mode = "",
                              effective_profile = "", detector_schema = "",
                              bmc_ip = "", bmc_ip_source = "",
                              bmc_ip_detected_at = "", detection_gpu = NULL) {
  row <- cops_agent_enroll_token_consume(token)
  if (is.null(row)) {
    return(list(ok = FALSE, error = list(status = "authorization",
                message = "invalid or expired enrollment credential")))
  }
  signed <- cops_agent_sign_csr(csr)
  if (is.null(signed)) {
    return(list(ok = FALSE, error = list(status = "backend_failure",
                message = "CA signing failed")))
  }
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  agent_id <- paste0("agent-", substr(cops_registry_sha256(csr), 1L, 12L))
  # Bind to an existing asset when the enrolling host is already known via
  # inventory aliases (e.g. SSH hostname), so enrollment upgrades the same
  # asset instead of forking a second identity for one machine.  Only real
  # names resolve (reported hostname/fqdn + short form) — no naming
  # transforms; an alias hit means the name was verified by its source.
  asset_id <- NULL
  bound_by_bmc <- FALSE
  names <- unique(c(hostname, fqdn))
  candidates <- names
  for (nm in names) {
    short <- sub("\\..*$", "", nm)
    if (nzchar(short)) candidates <- unique(c(candidates, short))
  }
  for (nm in candidates) {
    hit <- cops_registry_alias_lookup(nm, con)
    if (!is.null(hit) && nzchar(cops_registry_str(hit$asset_id) %||% "")) {
      asset_id <- hit$asset_id
      break
    }
  }
  if (is.null(asset_id)) {
    # BMC-IP bind: the agent's reported BMC address is a physical
    # identity — a unique claimant binds the enrolling agent to that
    # asset even when every name candidate missed (renamed hosts, stale
    # inventory labels).  Ambiguous claims stay unbound: never pick a
    # silent winner on shared/mismatched management addresses.
    nb <- cops_bmc_ip_normalize(bmc_ip)
    if (!is.na(nb)) {
      claim <- cops_registry_query(con,
        "SELECT asset_id, agent_bmc_ip, bmc_ip, bmc_ip_assigned
           FROM assets
          WHERE (agent_bmc_ip IS NOT NULL AND agent_bmc_ip != '')
             OR (bmc_ip IS NOT NULL AND bmc_ip != '')
             OR (bmc_ip_assigned IS NOT NULL AND bmc_ip_assigned != '')")
      if (!is.null(claim) && nrow(claim)) {
        hit_i <- which(vapply(seq_len(nrow(claim)), function(i) {
          vals <- c(cops_bmc_ip_normalize(claim$agent_bmc_ip[i]),
                    cops_bmc_ip_normalize(claim$bmc_ip[i]),
                    cops_bmc_ip_normalize(claim$bmc_ip_assigned[i]))
          any(!is.na(vals) & vals == nb)
        }, logical(1)))
        if (length(hit_i) == 1L) {
          asset_id <- claim$asset_id[hit_i]
          bound_by_bmc <- TRUE
        }
      }
    }
  }
  if (is.null(asset_id)) asset_id <- cops_asset_new_id(agent_id)
  # Identity and profile lifecycles are separate (Part J): `profile`
  # here is the REQUESTED setup mode — "auto" or an explicit lock —
  # never a resolved hardware class.  The registry `profile` column
  # records the EFFECTIVE profile the node actually runs.
  req_profile <- if (nzchar(profile))
    cops_profile_normalize(profile) else
    cops_profile_normalize(cops_registry_str(row$profile) %||% "auto")
  mode <- tolower(cops_or_dash(profile_mode, ""))
  if (!nzchar(mode)) {
    # Only an explicit operator role is a lock — "auto"/"" are request
    # defaults, not intent; they stay auto (legacy_auto_profile
    # semantics — detection keeps authority).  Retired tokens normalize
    # to "auto" upstream, so they can never reach the locked branch.
    mode <- if (req_profile %in% c("auto", ""))
      "auto" else "locked"
  }
  # Boundary normalization — legacy agent tokens (compute, vm_guest,
  # rack-pdu, cluster_head) land canonical; retired classifications
  # (vm-guest/hypervisor/generic) land on "auto" = unresolved.
  det <- cops_profile_normalize(cops_or_dash(as.character(detected_profile), ""))
  eff <- cops_profile_normalize(cops_or_dash(effective_profile, ""))
  if (identical(mode, "auto")) {
    # Auto: effective = reported effective > detected > inventory > auto.
    if (!nzchar(eff) || identical(eff, "auto")) {
      eff <- if (nzchar(det) && !identical(det, "auto")) det else ""
    }
    if (!nzchar(eff)) {
      inv_name <- NULL
      if (!is.null(asset_id)) {
        row_a <- tryCatch(cops_registry_get_asset(asset_id, con),
                          error = function(e) NULL)
        inv_name <- cops_registry_str(row_a$inventory_name)
      }
      inv_p <- cops_agent_inventory_profile(
        c(cops_registry_str(hostname), cops_registry_str(fqdn), inv_name))
      eff <- if (!is.null(inv_p) && nzchar(inv_p)) inv_p else "auto"
    }
  } else {
    # Locked: the operator-requested profile IS the effective profile.
    eff <- if (identical(req_profile, "auto")) det else req_profile
    if (!nzchar(eff) || identical(eff, "auto")) eff <- "auto"
  }
  upsert <- list(
    asset_id = asset_id, agent_id = agent_id,
    # A live enrolling agent IS the proof this asset is a compute node —
    # promote agent-less "infra" rows (created by pre-agent inventory
    # imports) into the server lane so the collection merge emits the
    # node record instead of routing it to the SNMP infrastructure list.
    asset_kind = "server",
    os_hostname = cops_registry_str(hostname),
    fqdn = cops_registry_str(fqdn),
    profile = eff,
    profile_mode = mode,
    profile_source = if (identical(mode, "auto"))
      "auto_detection" else "operator_lock",
    detector_schema = cops_registry_str(detector_schema),
    agent_version = cops_registry_str(agent_version),
    certificate_serial = signed$serial,
    certificate_expiry = signed$expiry,
    # The issued cert's fingerprint is enrolled identity proof: the first
    # post-enroll heartbeat's TLS peer resolves through this value, so no
    # credential-free TOFU window exists between enrollment and binding.
    certificate_fingerprint = signed$fingerprint,
    # BMC-IP canonical identity reported at enrollment — reconciliation
    # matches it against racks.csv right after the upsert below.
    agent_bmc_ip = {
      b <- cops_bmc_ip_normalize(bmc_ip)
      if (!is.na(b)) b else NULL
    },
    bmc_ip_source = {
      s <- cops_registry_str(bmc_ip_source)
      if (!is.na(s) && nzchar(s)) s else NULL
    },
    bmc_ip_detected_at = {
      t <- cops_registry_str(bmc_ip_detected_at)
      if (!is.na(t) && nzchar(t)) t else NULL
    },
    # v16 verified marker at bind time: an enrolling agent whose reported
    # BMC equals the bound asset's operator assignment is immediately
    # verified; a divergent report clears the marker (enrollment never
    # writes the assignment columns themselves).
    bmc_ip_verified_at = {
      pre_a <- tryCatch(cops_registry_get_asset(asset_id, con),
                        error = function(e) NULL)
      asg_n <- cops_bmc_ip_normalize(
        cops_registry_str((pre_a %||% list())$bmc_ip_assigned))
      nb_enr <- cops_bmc_ip_normalize(bmc_ip)
      if (!is.na(asg_n) && nzchar(asg_n)) {
        if (!is.na(nb_enr) && identical(nb_enr, asg_n))
          cops_registry_now() else ""
      } else NULL
    },
    status = "registered")
  # BMC-bound enrollment: the physical address proved the asset while
  # every name missed — the inventory label is stale by definition, so
  # the live agent's hostname becomes canonical (server-asset hostnames
  # are agent-owned).
  enr_host <- cops_registry_str(hostname)
  if (isTRUE(bound_by_bmc) && !is.na(enr_host) && nzchar(enr_host)) {
    upsert$canonical_hostname <- enr_host
    upsert$inventory_name <- enr_host
  }
  # Detection + route facts — provenance for the effective profile and
  # the verified management route COPS may use for this agent.
  if (nzchar(det)) {
    upsert$detected_profile <- det
    upsert$physical_profile <- det
    upsert$detection_json <- jsonlite::toJSON(list(
      detected_profile = det,
      confidence = cops_or_dash(detection_confidence, ""),
      evidence = detection_evidence %||% list(),
      # Compact GPU provider summary (detector `gpu` block) — provider
      # names/probe health live here, absent for pre-v3-wire agents.
      gpu = detection_gpu %||% list(),
      operational_role = cops_or_dash(operational_role, "")),
      auto_unbox = TRUE)
  }
  if (is.list(network_facts) && length(network_facts)) {
    upsert$network_json <- jsonlite::toJSON(network_facts,
                                          auto_unbox = TRUE)
    # The enrolled management route becomes the preferred verified route
    # for management -> agent traffic.
    src_ip <- cops_or_dash(network_facts$selected_source_ip, "")
    mgmt_ip <- cops_or_dash(network_facts$management_ip, "")
    route_ips <- unique(c(mgmt_ip, src_ip))
    route_ips <- route_ips[nzchar(route_ips)]
    if (length(route_ips)) {
      upsert$routes_json <- jsonlite::toJSON(
        list(agent = route_ips,
             mgmt = list(interface = cops_or_dash(
                           network_facts$selected_interface, ""),
                         cidr = cops_or_dash(
                           network_facts$network_cidr, ""))),
        auto_unbox = TRUE)
    }
  }
  cops_registry_upsert_asset(upsert, con)
  # Seed update-plane defaults when unset (re-enrollment must not clobber
  # a policy/channel the operator already configured).
  seeded <- cops_registry_get_asset(asset_id, con)
  if (!is.null(seeded)) {
    fill <- list(asset_id = asset_id)
    if (is.na(cops_registry_str(seeded$installed_version)))
      fill$installed_version <- cops_registry_str(agent_version)
    if (is.na(cops_registry_str(seeded$update_channel)))
      fill$update_channel <- "production"
    if (is.na(cops_registry_str(seeded$update_policy)))
      fill$update_policy <- "manual"
    if (length(fill) > 1L) cops_registry_upsert_asset(fill, con)
    # A terminal-failed update is moot once the enrolled build IS the
    # failed job's target — the flag tracks the current identity's update
    # plane and this identity just proved the outcome.  Job rows remain
    # as history; only the live asset flag clears.
    lur <- cops_registry_str(seeded$last_update_result %||% "")
    luj <- cops_registry_str(seeded$last_update_job %||% "")
    if (lur %in% c("FAILED", "UNCONFIRMED", "ROLLED_BACK") &&
        nzchar(luj)) {
      uj <- cops_registry_query(con,
        "SELECT desired_version FROM update_jobs WHERE job_id = ?",
        list(luj))
      vnorm <- function(x) gsub("-0\\.", ".", cops_registry_str(x %||% ""))
      dv <- if (nrow(uj)) cops_registry_str(uj$desired_version[1L]) else ""
      # 'latest' resolves to the newest published wheel — the failed
      # job's intent, not a literal string.
      if (!nzchar(dv) || identical(dv, "latest")) {
        dv <- tryCatch(if (exists("cops_agent_latest_published_version"))
          cops_agent_latest_published_version() else "",
          error = function(e) "")
        dv <- vnorm(dv)
      }
      if (nrow(uj) && nzchar(dv) && identical(vnorm(agent_version), dv)) {
        cops_registry_upsert_asset(list(
          asset_id = asset_id, last_update_job = "",
          last_update_result = ""), con)
      }
    }
  }
  for (al in c(hostname, fqdn, agent_id)) {
    cops_registry_add_alias(asset_id, al, "enrollment", "authoritative", con)
  }
  cops_registry_exec(con,
    "UPDATE enrollment_tokens SET asset_id = ? WHERE token_hash = ?",
    list(asset_id, cops_registry_sha256(token)))
  # Bootstrap-minted enr-*: enrollment success consumes the bootstrap
  # session and binds job -> agent_id -> asset_id.  One bst-* can never
  # produce a second identity.
  bs_job <- cops_registry_str(row$bootstrap_job)
  if (!is.na(bs_job) && nzchar(bs_job)) {
    tryCatch(cops_agent_bootstrap_bind(bs_job, agent_id, asset_id,
                                     hostname = hostname),
             error = function(e)
               cops_swallow_log(sprintf(
                 "bootstrap session bind (job %s, agent %s)",
                 bs_job, agent_id), e))
  }
  # A fresh enrollment may introduce a new live BMC key — mark inventory
  # dirty; the coalesced sync appends/binds the row.  No identity
  # reconciliation pass exists anymore.
  if (exists("cops_inventory_live_dirty", mode = "function")) {
    tryCatch(if (exists("cops_inventory_live_dirty_routed", mode = "function"))
      cops_inventory_live_dirty_routed() else cops_inventory_live_dirty(),
      error = function(e) NULL)
  }
  list(ok = TRUE, data = list(
    agent_id = agent_id, asset_id = asset_id,
    profile = profile,
    certificate = signed$certificate,
    ca_certificate = signed$ca_certificate,
    # The management CA is distributed alongside the agent CA so
    # cops-updater can verify management-role certificates by issuer.
    mgmt_ca_certificate = cops_mgmt_ca_pem(),
    certificate_serial = signed$serial,
    certificate_expiry = signed$expiry))
}

# ---------------------------------------------------------------------------
# Heartbeat
# ---------------------------------------------------------------------------

#' Intake an agent heartbeat.  Returns the desired-state reply.
#'
#' Cryptographic binding: when the transport supplies
#' ``payload[["_peer_cert_fingerprint"]]`` (stamped by the cops-api edge
#' from the TLS peer cert), the certificate resolves its OWNING asset and
#' the payload's agent_id must match it — payload identity is never
#' trusted ahead of certificate identity.  An unknown cert may bind to an
#' unbound (legacy) asset only when the edge also verified a live
#' enrollment credential (``_peer_enrollment_cred``); enrollment itself
#' records the fingerprint it issued, so fresh installs never need TOFU.
cops_agent_heartbeat <- function(payload) {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  agent_id <- cops_registry_str(payload$agent_id)
  if (is.na(agent_id)) {
    return(list(ok = FALSE, error = list(status = "invalid_request",
                message = "agent_id required")))
  }
  peer_fp <- cops_registry_str(payload[["_peer_cert_fingerprint"]])
  rows <- cops_registry_find_asset("agent_id", agent_id, con)
  prev0 <- if (length(rows)) rows[[1]] else NULL
  if (!is.na(peer_fp)) {
    reported <- cops_registry_str(payload$certificate_fingerprint)
    if (!is.na(reported) && !identical(reported, peer_fp)) {
      return(list(ok = FALSE, error = list(
        status = "certificate_mismatch",
        message = "reported certificate_fingerprint does not match the TLS peer")))
    }
    # Reverse binding — the certificate identifies the asset BEFORE the
    # payload is trusted: the peer fingerprint resolves its owner and the
    # payload's agent_id must equal the registered one.  The edge enforces
    # the same check; this path re-validates because the payload could have
    # arrived through a dispatcher that never saw the TLS peer.
    owners <- cops_registry_find_asset("certificate_fingerprint", peer_fp, con)
    owner <- if (length(owners)) owners[[1]] else NULL
    if (!is.null(owner)) {
      if (!identical(cops_registry_str(owner$agent_id), agent_id)) {
        return(list(ok = FALSE, error = list(
          status = "certificate_mismatch",
          message = "peer certificate is enrolled to a different agent identity")))
      }
    } else {
      bound <- cops_registry_str(prev0$certificate_fingerprint %||% NULL)
      if (!is.na(bound)) {
        return(list(ok = FALSE, error = list(
          status = "certificate_mismatch",
          message = "peer certificate does not match enrolled agent identity")))
      }
      # Unknown cert on an unbound (legacy) asset: binding requires the
      # explicit enrollment credential the edge verified — never a silent
      # TOFU of an arbitrary valid agent-CA certificate.
      if (!isTRUE(payload[["_peer_enrollment_cred"]])) {
        return(list(ok = FALSE, error = list(
          status = "certificate_unknown",
          message = "peer certificate is not enrolled; binding requires a valid enrollment credential")))
      }
      if (!is.null(prev0)) {
        cops_registry_upsert_asset(
          list(asset_id = prev0$asset_id, certificate_fingerprint = peer_fp),
          con)
      }
    }
  }
  rows <- if (is.null(prev0)) rows else cops_registry_find_asset(
    "agent_id", agent_id, con)
  now <- cops_registry_now()
  prev <- if (length(rows)) rows[[1]] else NULL
  if (!is.null(prev)) {
    asset_id <- prev$asset_id
    # No identity-conflict state exists anymore — identity is the BMC
    # key; collisions are sync-integrity diagnostics, not asset state.
    status <- if (identical(cops_registry_str(prev$lifecycle_state),
                            "retired")) "retired"
      else "healthy"
  } else {
    asset_id <- cops_asset_new_id(agent_id)
    status <- "enrollment_pending"
  }
  hb_host_in <- cops_registry_str(payload$hostname)
  # Canonical hostname convergence: the bound agent's OS hostname is the
  # canonical name.  A change is a fact, not a conflict — the old name
  # becomes an old_hostname alias and the move is journaled to history.
  canon_field <- if (!is.null(prev)) {
    prev_c <- cops_registry_str(prev$canonical_hostname)
    if (is.na(prev_c)) cops_registry_str(prev$os_hostname) else prev_c
  } else NA_character_
  hostname_changed <- !is.null(prev) && !is.na(hb_host_in) &&
    nzchar(hb_host_in) && !is.na(canon_field) &&
    !identical(tolower(hb_host_in), tolower(canon_field))
  # Retired assets: record forensic facts but never reactivate — status and
  # lifecycle stay retired, canonical hostname does not move.
  is_retired <- !is.null(prev) &&
    identical(cops_registry_str(prev$lifecycle_state), "retired")
  cops_registry_upsert_asset(list(
    asset_id = asset_id, agent_id = agent_id,
    # A live heartbeat proves the server lane: promote agent-less "infra"
    # rows so the collection merge keeps emitting this node's record.
    asset_kind = "server",
    os_hostname = cops_registry_str(payload$hostname),
    canonical_hostname = if (!is_retired && !is.na(hb_host_in) &&
      nzchar(hb_host_in)) hb_host_in else NULL,
    fqdn = cops_registry_str(payload$fqdn),
    profile = cops_registry_str(payload$profile),
    machine_id_hash = cops_registry_str(payload$machine_id_hash),
    product_uuid = cops_registry_str(payload$product_uuid),
    serial = cops_registry_str(payload$serial),
    # BMC-IP canonical identity — the agent-reported value lands on
    # agent_bmc_ip (never overwriting inventory's bmc_ip); reconciliation
    # decides whether it becomes the bound canonical_id.
    agent_bmc_ip = {
      b <- cops_bmc_ip_normalize(payload$bmc_ip)
      if (!is.na(b)) b else NULL
    },
    bmc_ip_source = {
      s <- cops_registry_str(payload$bmc_ip_source)
      if (!is.na(s) && nzchar(s)) s else NULL
    },
    bmc_ip_detected_at = {
      t <- cops_registry_str(payload$bmc_ip_detected_at)
      if (!is.na(t) && nzchar(t)) t else NULL
    },
    # v16: refresh the verified marker — when the operator assignment
    # (bmc_ip_assigned — heartbeat NEVER writes it) equals this beat's
    # normalized agent report, stamp; a divergent report clears it.
    # NULL when no assignment exists (column left untouched).
    bmc_ip_verified_at = {
      asg <- cops_registry_str((prev %||% list())$bmc_ip_assigned)
      asg_n <- cops_bmc_ip_normalize(asg)
      hb_bmc <- cops_bmc_ip_normalize(payload$bmc_ip)
      if (!is.na(asg_n) && nzchar(asg_n)) {
        if (!is.na(hb_bmc) && identical(hb_bmc, asg_n)) now else ""
      } else NULL
    },
    agent_version = cops_registry_str(payload$version),
    api_version = cops_registry_str(payload$api_version),
    schema_version = cops_registry_str(payload$schema_version),
    installed_version = cops_registry_str(payload$version),
    # The TLS peer fingerprint is authoritative — same contract as the
    # Python hot path: a bound asset that heartbeats without reporting its
    # own fingerprint must keep its enrolled binding, not be nulled by the
    # absent payload field.  NULL here means "leave the stored value alone"
    # (the upsert skips NULL columns).
    certificate_fingerprint = if (!is.na(peer_fp)) peer_fp else {
      fp <- cops_registry_str(payload$certificate_fingerprint)
      if (!is.na(fp)) fp else NULL
    },
    capabilities_json = payload$capabilities %||% NULL,
    health_json = payload$health %||% NULL,
    agent_uptime_s = cops_registry_str(payload$agent_uptime_s),
    virt_json = payload$virtualization %||% NULL,
    # Detection + route facts refresh on every beat.  AUTO mode (the
    # default) is authoritative: the registry's effective profile
    # follows the agent-reported value — never left stale after the
    # agent reconciled.  LOCKED mode records the operator pin only.
    detected_profile = {
      d <- cops_profile_normalize(
        cops_registry_str(payload$detected_profile) %||% "")
      if (nzchar(d)) d else NULL
    },
    detector_schema = {
      s <- cops_registry_str(payload$detector_schema)
      if (!is.na(s) && nzchar(s)) s else NULL
    },
    physical_profile = {
      d <- cops_profile_normalize(
        cops_registry_str(payload$detected_profile) %||% "")
      if (nzchar(d)) d else NULL
    },
    profile_mode = {
      m <- tolower(cops_registry_str(payload$profile_mode))
      if (!is.na(m) && m %in% c("auto", "locked")) m else NULL
    },
    profile_source = {
      s <- cops_registry_str(payload$profile_source)
      if (!is.na(s) && nzchar(s)) s else NULL
    },
    profile_previous = {
      p <- cops_registry_str(payload$profile_previous)
      if (!is.na(p) && nzchar(p)) p else NULL
    },
    profile = {
      # AUTO reconciliation: the agent's reported effective profile is
      # authoritative (auto_detection already applied on the node — the
      # registry mirrors it).  Locked/absent mode leaves the operator's
      # profile untouched.
      mode <- tolower(cops_registry_str(payload$profile_mode))
      eff <- cops_profile_normalize(
        cops_registry_str(payload$profile_effective %||%
                          payload$profile) %||% "")
      if (!is.na(mode) && identical(mode, "auto") &&
          nzchar(eff)) eff else NULL
    },
    detection_json = if (!is.null(payload$detection_evidence))
      jsonlite::toJSON(list(
        detected_profile = cops_or_dash(payload$detected_profile, ""),
        confidence = cops_or_dash(payload$detection_confidence, ""),
        evidence = payload$detection_evidence %||% list(),
        # Compact GPU provider summary — which providers fired and which
        # probes failed (absent when an older agent does not send it).
        gpu = payload$detection_gpu %||% list(),
        operational_role = cops_or_dash(payload$operational_role, "")),
        auto_unbox = TRUE) else NULL,
    network_json = if (is.list(payload$network_facts) &&
                       length(payload$network_facts))
      jsonlite::toJSON(payload$network_facts, auto_unbox = TRUE)
      else NULL,
    status = if (is_retired) "retired" else status,
    lifecycle_state = if (is_retired) "retired" else NULL,
    last_seen = now), con)

  # Slurm identity mapping — the agent is the source of truth:
  # NodeName/NodeHostName = agent hostname, NodeAddr = primary fabric IP.
  hb_host <- cops_registry_str(payload$hostname)
  addrs <- unlist(payload$addresses %||% character(0))
  priv <- addrs[grepl("^192\\.168\\.|^10\\.|^172\\.(1[6-9]|2[0-9]|3[01])\\.",
                      addrs)]
  addr <- if (length(priv)) priv[1L] else
    if (length(addrs)) addrs[1L] else NULL
  if (is.null(addr) && !is.na(hb_host) && nzchar(hb_host)) {
    # Older agents don't send addresses — resolve the reported hostname.
    ent <- tryCatch(system2("getent", c("ahostsv4", shQuote(hb_host)),
                            stdout = TRUE, stderr = FALSE, timeout = 3),
                    error = function(e) character(0))
    addr <- if (length(ent)) sub("\\s.*", "", ent[1L]) else NULL
  }
  # Update-plane defaults for assets enrolled before these fields were
  # seeded — set once, never overwrite operator choices.
  asset_now <- cops_registry_get_asset(asset_id, con)
  if (!is.null(asset_now)) {
    fill <- list(asset_id = asset_id)
    if (is.na(cops_registry_str(asset_now$update_channel)))
      fill$update_channel <- "production"
    if (is.na(cops_registry_str(asset_now$update_policy)))
      fill$update_policy <- "manual"
    if (length(fill) > 1L) cops_registry_upsert_asset(fill, con)
  }
  if (!is.na(hb_host) && nzchar(hb_host)) {
    # Self-reported Slurm identity is a bootstrap hint only: it seeds the
    # registry when nothing is known yet, but the controller identity-map
    # (authoritative provenance) owns slurm_* once populated.  Writing it
    # unconditionally made heartbeat and controller values flap on nodes
    # where NodeName != os_hostname (e.g. node340 vs node340t).
    seed_field <- function(field, value) {
      cur <- cops_registry_str(asset_now[[field]])
      if (!is.na(cur) && nzchar(cur)) return(invisible(FALSE))
      if (exists("cops_identity_merge_field")) {
        return(cops_identity_merge_field(asset_id, field, value,
                                         "agent-slurm-local", "validated", con))
      }
      upd <- list(asset_id = asset_id)
      upd[[field]] <- cops_registry_str(value)
      if (!is.na(upd[[field]])) cops_registry_upsert_asset(upd, con)
      invisible(TRUE)
    }
    seed_field("slurm_name", hb_host)
    seed_field("slurm_hostname", hb_host)
    seed_field("slurm_addr", cops_registry_str(addr))
  }
  for (al in c(payload$hostname, payload$fqdn, agent_id)) {
    cops_registry_add_alias(asset_id, al, "heartbeat", "authoritative", con)
  }
  # Every agent-reported address is an ip alias (route + node UI).  NIC
  # names arrive in the identity document's interfaces; heartbeats carry
  # the flat address list.
  for (a in addrs_all <- unlist(payload$addresses %||% character(0))) {
    if (grepl("^[0-9.]+$", a))
      cops_registry_add_alias(asset_id, a, "heartbeat", "authoritative",
                              con, kind = "ip")
  }
  # Hostname change: keep the old canonical as an INACTIVE old_hostname
  # alias and journal the lifecycle event — no warning, no conflict.
  # Retired assets keep forensic alias evidence but get no lifecycle event
  # and never reactivate.
  if (isTRUE(hostname_changed)) {
    cops_registry_add_alias(asset_id, canon_field, "heartbeat",
                            "authoritative", con, kind = "old_hostname",
                            active = 0L)
    cur <- cops_registry_get_asset(asset_id, con)
    retired <- identical(cops_registry_str(cur$lifecycle_state), "retired")
    if (exists("cops_asset_history_write") && !retired) {
      cops_asset_history_write(asset_id, "hostname_changed",
        state = list(hostname = hb_host_in,
                     rack = cops_registry_str(cur$rack),
                     ru = cops_registry_str(cur$ru),
                     height = cops_registry_str(cur$height),
                     profile = cops_registry_str(cur$profile),
                     bmc_ip = cops_registry_str(cur$bmc_ip),
                     lifecycle_state =
                       cops_registry_str(cur$lifecycle_state) %||% "active"),
        changed_by = "agent-heartbeat", con = con)
    }
  }

  # Persist the agent's self-reported IPs as routes — the signed cert covers
  # them as IP SANs, so they are the last-resort route when no registered
  # name passes TLS verification.
  addrs_all <- unlist(payload$addresses %||% character(0))
  addrs_all <- addrs_all[grepl("^[0-9.]+$", addrs_all)]
  asset_routes <- cops_registry_get_asset(asset_id, con)
  routes <- tryCatch(jsonlite::fromJSON(
    as.character(asset_routes$routes_json %||% "{}")),
    error = function(e) list())
  # The verified management route — interface + CIDR the agent selected
  # under the COPS_MGMT policy.  It is the preferred route class; other
  # self-reported IPs stay as TLS-covered fallbacks only.
  nf <- payload$network_facts
  if (is.list(nf) && nzchar(cops_or_dash(nf$selected_source_ip, ""))) {
    routes$mgmt <- list(
      interface = cops_or_dash(nf$selected_interface, ""),
      source_ip = cops_or_dash(nf$selected_source_ip, ""),
      cidr = cops_or_dash(nf$network_cidr, ""),
      mgmt_ip = cops_or_dash(nf$management_ip, ""))
    if (!(nf$selected_source_ip %in% addrs_all))
      addrs_all <- c(nf$selected_source_ip, addrs_all)
  }
  if ((length(addrs_all) &&
       !identical(sort(unlist(routes$agent %||% character(0))),
                  sort(addrs_all))) || is.list(nf)) {
    routes$agent <- as.list(addrs_all)
    cops_registry_upsert_asset(list(
      asset_id = asset_id,
      routes_json = as.character(jsonlite::toJSON(routes, auto_unbox = TRUE))),
      con)
  }

  # Inventory live-truth: a changed BMC identity, hostname or profile marks
  # racks.csv dirty — the coalesced cops_inventory_live_sync pass upserts
  # this agent's canonical row by normalized BMC key (one write per sweep,
  # never one per heartbeat).
  bmc_now <- cops_bmc_ip_normalize(payload$bmc_ip)
  bmc_prev <- cops_bmc_ip_normalize(
    (prev %||% list())$agent_bmc_ip %||% (prev %||% list())$bmc_ip)
  if (exists("cops_inventory_live_dirty", mode = "function") &&
      (isTRUE(hostname_changed) ||
       !identical(is.na(bmc_now), is.na(bmc_prev)) ||
       (!is.na(bmc_now) && !identical(bmc_now, bmc_prev)))) {
    tryCatch(if (exists("cops_inventory_live_dirty_routed", mode = "function"))
      cops_inventory_live_dirty_routed() else cops_inventory_live_dirty(),
      error = function(e) NULL)
  }

  # Desired state: pending update request survives agent downtime.
  asset <- cops_registry_get_asset(asset_id, con)

  # Agent-provisioned BMC account — the generated per-node credential
  # rides this mTLS beat only until acknowledged (send-until-acked): the
  # reply carries bmc_account_stored; the agent re-sends when the store
  # loses the record, so a wiped file self-heals.  The store key is the
  # asset's PRE-BEAT enrolled name (canonical/os_hostname from before
  # this beat's upsert) — canonical_hostname converges to whatever the
  # beat reports, so keying on the post-upsert value would let a forged
  # hostname claim another node's credential record.  Storage failure
  # must never reject the beat.
  bmc_cred_host <- tolower(cops_or_dash(
    cops_registry_str((prev %||% list())$canonical_hostname), ""))
  if (!nzchar(bmc_cred_host))
    bmc_cred_host <- tolower(cops_or_dash(
      cops_registry_str((prev %||% list())$os_hostname), ""))
  if (!nzchar(bmc_cred_host))
    bmc_cred_host <- tolower(cops_or_dash(payload$hostname, ""))
  bmc_account_stored <- ""
  # Skip-lane warning: a beat carrying bmc_account needs the creds lane,
  # and a silent exists()-gate skip drops the credential with no trace
  # (a headless flush without bmc_creds_service.R sourced does exactly
  # this).  Warn once per process so the missing source surfaces.
  if (is.list(payload$bmc_account) &&
      !exists("cops_bmc_creds_store_agent", mode = "function") &&
      !isTRUE(get0(".cops_bmc_lane_warned", envir = .GlobalEnv,
                   ifnotfound = FALSE))) {
    assign(".cops_bmc_lane_warned", TRUE, envir = .GlobalEnv)
    message(sprintf(
      "[heartbeat] bmc_account present but cops_bmc_creds_store_agent not sourced; credential lane skipped (host=%s)",
      cops_or_dash(bmc_cred_host, "?")))
  }
  if (exists("cops_bmc_creds_store_agent", mode = "function") &&
      nzchar(bmc_cred_host)) {
    # Attempt the store when the beat carries the account; the flag is
    # ALWAYS the stored record's account_id ("" when absent) — the agent
    # only stops re-sending when the credential it holds is the one that
    # landed, so an ack can't be forged for a different password and a
    # wiped store re-arms reporting.  Storage failure must never reject
    # the beat.
    if (is.list(payload$bmc_account)) {
      # First-beat guard: with no enrolled row the key is the CLAIMED
      # hostname — a not-yet-enrolled agent must not overwrite a record
      # already provisioned under that name by a different asset.  An
      # unclaimed name still bootstraps normally; a refused write echoes
      # the existing record's id, so the claim stays unacked (resend)
      # until enrollment gives the beat an enrolled key.
      allow_store <- TRUE
      if (is.null(prev)) {
        existing <- tryCatch({
          p <- cops_bmc_creds_path()
          if (nzchar(cops_or_dash(p, "")) && file.exists(p)) {
            cfg <- tryCatch(jsonlite::fromJSON(p, simplifyVector = FALSE),
                            error = function(e) NULL)
            (cfg$node_credentials %||% list())[[bmc_cred_host]]
          }
        }, error = function(e) NULL)
        allow_store <- !is.list(existing)
      }
      if (allow_store)
        tryCatch(cops_bmc_creds_store_agent(bmc_cred_host,
                                          payload$bmc_account),
                 error = function(e) cops_swallow_log("bmc_account store", e))
    }
    bmc_account_stored <- tryCatch({
      p <- cops_bmc_creds_path()
      rec <- if (nzchar(cops_or_dash(p, "")) && file.exists(p)) {
        cfg <- tryCatch(jsonlite::fromJSON(p, simplifyVector = FALSE),
                        error = function(e) NULL)
        (cfg$node_credentials %||% list())[[bmc_cred_host]]
      }
      if (is.list(rec)) cops_or_dash(rec$account_id, "") else ""
    }, error = function(e) "")
    # Provisioning STATUS — the secret-free honest-negative lane.  A
    # failed in-band provision (no /dev/ipmi*, no free slot, commit
    # failure) is recorded with its reason so the migration panel can
    # tell actionable failures from not-yet-attempted nodes; without
    # this both read identically as "no account".  Same enrolled-name
    # keying as the credential record, same never-reject rule.
    if (is.list(payload$bmc_provision) &&
        exists("cops_bmc_creds_store_agent_status", mode = "function")) {
      allow_status <- TRUE
      if (is.null(prev)) {
        existing <- tryCatch({
          p <- cops_bmc_creds_path()
          if (nzchar(cops_or_dash(p, "")) && file.exists(p)) {
            cfg <- tryCatch(jsonlite::fromJSON(p, simplifyVector = FALSE),
                            error = function(e) NULL)
            (cfg$node_provision %||% list())[[bmc_cred_host]]
          }
        }, error = function(e) NULL)
        allow_status <- !is.list(existing)
      }
      if (allow_status)
        tryCatch(cops_bmc_creds_store_agent_status(
          bmc_cred_host, payload$bmc_provision),
          error = function(e) cops_swallow_log("bmc_provision status", e))
    }
  }

  # SSH certificate exchange — the beat's ssh_access request (host
  # pubkeys + applied_serial) drains through here for CA signing, keyed
  # by the same enrolled name as the credential store.  The reply
  # carries full material until the agent's applied_serial converges to
  # the stored serial, then a bare marker.  Signing failures never
  # reject the beat.
  ssh_reply <- NULL
  if (is.list(payload$ssh_access) && nzchar(bmc_cred_host) &&
      exists("cops_ssh_access_merge", mode = "function")) {
    ssh_reply <- tryCatch({
      mg <- cops_ssh_access_merge(bmc_cred_host, payload$ssh_access,
                                  asset = asset, payload = payload)
      if (isTRUE(mg$ok))
        cops_ssh_access_reply(
          bmc_cred_host,
          cops_or_dash(payload$ssh_access$applied_serial, ""))
    }, error = function(e) {
      cops_swallow_log("ssh_access merge", e)
      NULL
    })
  }

  desired <- NULL
  dv <- cops_registry_str(asset$desired_version %||% NA)
  iv <- cops_registry_str(asset$installed_version %||% "")
  if (!is.na(dv) && !identical(dv, iv)) {
    desired <- list(agent_version = dv)
  }
  # Desired profile — an operator-assigned profile the agent has not yet
  # confirmed effective rides the heartbeat reply so a managed node can
  # converge without a poll loop on the management side.  `auto` is
  # mode-intent (clear the lock): pending until the agent reports
  # profile_mode=auto; a concrete profile is pending until the reported
  # effective profile matches.  The node applies a diverging desired
  # profile as a clean reprovision (remove + reinstall + setup).
  dp <- cops_registry_str(asset$desired_profile %||% NA)
  eff <- cops_registry_str(asset$profile %||% "")
  pm  <- tolower(cops_registry_str(asset$profile_mode %||% ""))
  if (!is.na(dp) && nzchar(dp)) {
    pending <- if (identical(dp, "auto")) !identical(pm, "auto")
               else !identical(dp, eff)
    if (pending) desired$profile <- dp
  }
  # Server-advised heartbeat cadence — lets management tune fleet load
  # centrally without touching per-node config files.
  hb <- if (exists("cops_site")) {
    tryCatch(suppressWarnings(as.integer(cops_site()$agent_heartbeat_sec)),
             error = function(e) NA_integer_)
  } else NA_integer_
  if (is.na(hb) || hb < 30L) hb <- 300L
  edge_adv <- if (exists("cops_agent_edge_advertisement", mode = "function"))
    cops_agent_edge_advertisement() else NULL
  list(ok = TRUE, data = list(
    asset_id = asset_id, status = status,
    desired_state = desired,
    heartbeat_sec = hb,
    bmc_account_stored = bmc_account_stored,
    ssh = ssh_reply,
    edge = edge_adv))
}

#' Drain the edge heartbeat queue.  cops-api applies hot-path heartbeats
#' (liveness + desired-state reply) directly in sqlite and queues only the
#' payloads whose identity fields changed; this runs each through the full
#' R merge once per refresh cycle — batched, not one Rscript per beat.
#' Latest payload per agent_id wins; earlier duplicates are discarded.
cops_agent_heartbeat_drain <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  rows <- tryCatch(cops_registry_query(con,
    "SELECT id, payload FROM heartbeat_queue ORDER BY id"),
    error = function(e) data.frame())
  if (!nrow(rows)) return(0L)
  payloads <- vector("list", nrow(rows))
  for (i in seq_len(nrow(rows))) {
    payloads[[i]] <- tryCatch(
      jsonlite::fromJSON(rows$payload[i], simplifyVector = FALSE),
      error = function(e) NULL)
  }
  agent_ids <- vapply(payloads, function(p) {
    if (is.null(p)) "" else cops_or_dash(p$agent_id, "")
  }, character(1))
  keep <- !duplicated(agent_ids, fromLast = TRUE) & nzchar(agent_ids)
  # Unparseable payloads and superseded duplicates are still cleared —
  # they can never succeed.  Only ids whose merge actually applied are
  # deleted below; a failed payload stays queued for the next drain
  # instead of silently losing the identity/heartbeat merge.
  done_ids <- rows$id[!keep]
  for (i in which(keep)) {
    res <- tryCatch(cops_agent_heartbeat(payloads[[i]]),
                    error = function(e) e)
    if (inherits(res, "error") || !isTRUE(res$ok)) {
      cops_swallow_log(sprintf(
        "heartbeat drain queue id %s (agent %s)",
        rows$id[i], agent_ids[i]),
        if (inherits(res, "error")) res
        else simpleError(cops_or_dash(res$error$message %||%
                                      res$error$status, "merge rejected")))
    } else {
      done_ids <- c(done_ids, rows$id[i])
    }
  }
  if (length(done_ids))
    cops_registry_exec(con,
      sprintf("DELETE FROM heartbeat_queue WHERE id IN (%s)",
              paste(done_ids, collapse = ",")))
  sum(keep)
}

#' Drain the pushed-telemetry spool.  POST /api/v1/agents/telemetry (opt-in
#' via COPS_AGENT_TELEMETRY_PUSH) spools the agent's raw node record — the
#' same document the pull sweep's GET / fan-out returns — instead of
#' processing it inline, so per-node domain files (collection/ipmi|ssh/
#' <host>.json) land through the existing cops_process_raw_node_file()
#' splitter and the merge lease still serializes publication.
#'
#' Delete-on-success only: a payload whose processing raises is kept (with
#' attempts bumped) so a transient collector fault can never silently lose
#' a pushed record.  Malformed payloads (unparseable JSON, missing
#' hostname/collected_at) are poison — deleted immediately since they can
#' never succeed, and logged rather than silently dropped.
#'
#' After at least one payload lands, one merge publish runs under the
#' normal merge lease with COPS_COLLECTION_ORIGIN=scheduled so the UI
#' badge stays LIVE.  A contended lease is NOT forced: applied domain
#' files stay on disk and the next cycle publishes them.
cops_agent_telemetry_drain <- function(limit = 25L, publish = TRUE,
                                       con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  rows <- tryCatch(cops_registry_query(con, sprintf(
    "SELECT id, payload, attempts FROM telemetry_queue ORDER BY id LIMIT %d",
    as.integer(limit))), error = function(e) data.frame())
  if (!nrow(rows)) return(0L)

  applied <- 0L
  done_ids <- integer(0)
  retry_ids <- integer(0)
  for (i in seq_len(nrow(rows))) {
    payload <- tryCatch(
      jsonlite::fromJSON(rows$payload[i], simplifyVector = FALSE),
      error = function(e) NULL)
    host <- cops_or_dash(payload$hostname %||% "", "")
    collected_at <- cops_or_dash(payload$collected_at %||% "", "")
    if (is.null(payload) || !nzchar(host) || !nzchar(collected_at)) {
      # Poison record — can never succeed; drop it so it cannot wedge the
      # queue, but never silently.
      cops_swallow_log(sprintf(
        "telemetry drain dropping malformed queue id %s (host '%s')",
        rows$id[i], host),
        simpleError("missing hostname/collected_at"))
      done_ids <- c(done_ids, rows$id[i])
      next
    }
    process_one <- function(p, host) {
      tmp <- tempfile(pattern = paste0("cops-telemetry-", host, "-"),
                      fileext = ".json")
      on.exit(unlink(tmp))
      jsonlite::write_json(p, tmp, auto_unbox = TRUE, null = "null")
      cops_process_raw_node_file(tmp)
    }
    res <- tryCatch(process_one(payload, host), error = function(e) e)
    if (inherits(res, "error")) {
      cops_swallow_log(sprintf(
        "telemetry drain queue id %s (host %s)", rows$id[i], host), res)
      retry_ids <- c(retry_ids, rows$id[i])
    } else {
      done_ids <- c(done_ids, rows$id[i])
      applied <- applied + 1L
    }
  }
  if (length(done_ids))
    cops_registry_exec(con,
      sprintf("DELETE FROM telemetry_queue WHERE id IN (%s)",
              paste(done_ids, collapse = ",")))
  if (length(retry_ids))
    cops_registry_exec(con,
      sprintf("UPDATE telemetry_queue SET attempts = attempts + 1
               WHERE id IN (%s)",
              paste(retry_ids, collapse = ",")))

  # Publish once, under the merge lease, as scheduled-origin work.  A
  # contended lease surfaces as a busy error — honest: the domain files
  # are already applied, the next cycle publishes them.
  if (applied > 0L && isTRUE(publish) &&
      exists("cops_merge_collection", mode = "function")) {
    prev_origin <- Sys.getenv("COPS_COLLECTION_ORIGIN", unset = NA)
    Sys.setenv(COPS_COLLECTION_ORIGIN = "scheduled")
    on.exit(
      if (is.na(prev_origin)) Sys.unsetenv("COPS_COLLECTION_ORIGIN")
      else Sys.setenv(COPS_COLLECTION_ORIGIN = prev_origin),
      add = TRUE)
    tryCatch(cops_merge_collection(), error = function(e) {
      cops_swallow_log("telemetry drain merge publish", e)
    })
  }
  applied
}

# ---------------------------------------------------------------------------
# Fleet view
# ---------------------------------------------------------------------------

#' Fleet table for the Agent Management UI.
cops_agent_fleet <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  assets <- cops_registry_list_assets(con = con)
  if (!nrow(assets)) return(assets)
  assets$state_label <- vapply(seq_len(nrow(assets)), function(i) {
    cops_agent_status_label(as.list(assets[i, , drop = FALSE]))
  }, character(1))
  # Scope contract: a live agent not in racks.csv is UNPLACED, never a
  # conflict; registry-only ghosts keep their liveness label but are
  # filtered out of alertable surfaces by cops_assets_scope().
  if (exists("cops_assets_scope")) {
    assets <- cops_assets_scope(assets)
    unplaced <- assets$scope_unplaced & !assets$state_label %in%
      c("Retired", "Enrollment Pending", "No Agent", "Updating",
        "Update Failed", "Offline")
    assets$state_label[unplaced] <- "Unplaced"
    # Retired asset whose row is still in runtime racks.csv — a visible
    # operator inconsistency, never an implicit recommission.
    if ("inventory_present" %in% names(assets)) {
      rip <- tolower(cops_or_dash(assets$lifecycle_state, "")) == "retired" &
        !is.na(assets$inventory_present) &
        suppressWarnings(as.integer(assets$inventory_present)) == 1L
      assets$state_label[rip] <- "Retired / Inventory Present"
    }
  }
  assets
}

#' Single liveness contract — every consumer (scope, status labels, issues,
#' notifications, dashboards) reads these values.  Defaults match site.yml;
#' COPS_AGENT_STALE_SEC / COPS_AGENT_OFFLINE_SEC override via cops_site().
cops_agent_thresholds <- function() {
  stale <- 900L; offline <- 7200L
  if (exists("cops_site", mode = "function")) {
    site <- tryCatch(cops_site(), error = function(e) NULL)
    if (!is.null(site)) {
      s <- suppressWarnings(as.integer(site$agent_stale_sec))
      o <- suppressWarnings(as.integer(site$agent_offline_sec))
      if (is.finite(s) && s > 0) stale <- s
      if (is.finite(o) && o > 0) offline <- o
    }
  }
  list(stale_sec = stale, offline_sec = offline)
}

#' Human fleet status badge.
cops_agent_status_label <- function(a) {
  status <- as.character(a$status %||% "enrollment_pending")
  last_seen <- cops_registry_time(a$last_seen)
  age <- if (is.na(last_seen)) Inf else
    as.numeric(difftime(Sys.time(), last_seen, units = "secs"))
  dv <- as.character(a$desired_version %||% "")
  iv <- as.character(a$installed_version %||% "")
  if (is.na(dv)) dv <- ""
  if (is.na(iv)) iv <- ""
  cert_exp <- cops_registry_time(a$certificate_expiry)
  cert_days <- if (is.na(cert_exp)) Inf else
    as.numeric(difftime(cert_exp, Sys.time(), units = "days"))
  upd <- as.character(a$last_update_result %||% "")
  th <- cops_agent_thresholds()
  stale_sec <- th$stale_sec; offline_sec <- th$offline_sec
  if (identical(status, "retired") ||
      identical(tolower(as.character(a$lifecycle_state %||% "")),
                "retired")) return("Retired")
  if (identical(status, "enrollment_pending")) return("Enrollment Pending")
  # Agentless stubs (racks.csv rows, Slurm-only nodes) are not pending
  # agents — they may never run an agent at all.
  if (status %in% c("inventory_only", "slurm_only"))
    return("No Agent")
  if (upd %in% c("QUEUED", "DISPATCHED", "ACCEPTED",
                 "DOWNLOADING", "INSTALLING", "RESTARTING", "VERIFYING"))
    return("Updating")
  if (upd %in% c("FAILED", "UNCONFIRMED", "ROLLED_BACK"))
    return("Update Failed")
  if (cert_days < 30) return("Certificate Expiring")
  if (is.finite(age) && age > offline_sec) return("Offline")
  if (is.finite(age) && age > stale_sec) return("Stale")
  # "latest" is a moving target — resolve it against the published wheels
  # or every agent shows Update Available forever.
  if (nzchar(dv)) {
    want <- if (identical(dv, "latest"))
      cops_agent_latest_published() else dv
    norm <- function(x) gsub("-0\\.", ".", cops_registry_str(x %||% ""))
    if (nzchar(want) && !identical(norm(want), norm(iv)))
      return("Update Available")
  }
  if (identical(status, "healthy") || is.finite(age) && age <= stale_sec)
    return("Healthy")
  "Stale"
}

#' Resolve the agent HTTP route for an asset ("host" or "host:port").
#' Registry routes first, then fqdn/ssh_host/os_hostname; NA-aware.
# Transport helpers (cops_agent_route/scheme/ca/url/url_for_host/tls) live
# in R/api_client.R next to the curl layer — agent-facing call sites exist
# below the registry layer and must resolve without this file loaded.

# ---------------------------------------------------------------------------
# Update jobs
# ---------------------------------------------------------------------------

#' Create an update-job ATTEMPT.  request_id is always freshly minted per
#' attempt — it is the nonce the updater's replay protection consumes, so
#' a retry must never reuse the failed attempt's value.  `parent_id`
#' chains a retry back to the first attempt of the same logical update;
#' `attempt` is the 1-based position in that chain.
cops_agent_update_job_create <- function(asset_id, requested_by,
                                         desired_version = "latest",
                                         channel = "production",
                                         parent_id = NULL, attempt = 1L,
                                         group_id = NULL,
                                         channel_override = FALSE) {
  job_id <- sprintf("upd-%s-%04d",
                    format(Sys.time(), "%Y%m%d-%H%M%S"),
                    sample.int(9999L, 1L))
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  parent <- cops_or_dash(parent_id, job_id)
  cops_registry_exec(con,
    "INSERT INTO update_jobs
       (job_id, asset_id, requested_by, desired_version, channel, state,
        request_id, parent_id, group_id, attempt, channel_override,
        created_at)
     VALUES (?, ?, ?, ?, ?, 'QUEUED', ?, ?, ?, ?, ?, ?)",
    list(job_id, asset_id, requested_by, desired_version, channel,
         job_id, parent, group_id %||% NA,
         as.integer(attempt), as.integer(isTRUE(channel_override)),
         cops_registry_now()))
  # The job records the release channel; the asset's own update_channel is
  # operator policy and is never rewritten by a dispatch.
  cops_registry_upsert_asset(list(
    asset_id = asset_id, desired_version = desired_version,
    last_update_job = job_id,
    last_update_result = "QUEUED"), con)
  cops_agent_update_journal(job_id, "QUEUED",
                            sprintf("update job created (attempt %d)",
                                    as.integer(attempt)), con)
  # Arm the fast-cycle sweep flag — cops-refresh reconciles open update
  # work every ~2min pass while it exists instead of waiting out the
  # 30-minute node cycle.
  tryCatch(if (exists("cops_update_sweep_flag_arm"))
    cops_update_sweep_flag_arm(), error = function(e) NULL)
  job_id
}

#' Newest published cops-agent wheel version, memoized ~30s — fleet
#' status labelling calls this per row and cannot stat the repo each time.
.cops_latest_pub_cache <- new.env(parent = emptyenv())
cops_agent_latest_published <- function() {
  now <- Sys.time()
  cached <- .cops_latest_pub_cache$v
  if (!is.null(cached) &&
      as.numeric(difftime(now, .cops_latest_pub_cache$t,
                          units = "secs")) < 30)
    return(cached)
  v <- if (exists("cops_agent_latest_published_version"))
    tryCatch(cops_agent_latest_published_version(), error = function(e) "")
    else ""
  .cops_latest_pub_cache$v <- v
  .cops_latest_pub_cache$t <- now
  v
}

cops_agent_update_job_state <- function(job_id, state, detail = "",
                                        con = NULL, error_code = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  now <- cops_registry_now()
  terminal <- state %in% c("COMPLETED", "SUCCESS", "FAILED", "UNCONFIRMED",
                           "ROLLED_BACK")
  cops_registry_exec(con,
    sprintf("UPDATE update_jobs SET state = ?, detail = ?, error_code = ?%s
             WHERE job_id = ?",
            if (terminal) ", finished_at = ?" else
              if (state == "DISPATCHED") ", dispatched_at = ?" else ""),
    if (terminal || state == "DISPATCHED") {
      list(state, detail, error_code %||% NA, now, job_id)
    } else {
      list(state, detail, error_code %||% NA, job_id)
    })
  df <- cops_registry_query(con,
    "SELECT asset_id FROM update_jobs WHERE job_id = ?", list(job_id))
  if (nrow(df)) {
    upd <- list(asset_id = df$asset_id[1L], last_update_result = state)
    # Terminal failure clears the desired version — heartbeat stops pushing
    # it and the agent stops converging on a dead target.  SUCCESS leaves
    # it set: installed_version catches up and the push stops naturally.
    if (state %in% c("FAILED", "UNCONFIRMED", "ROLLED_BACK")) {
      upd$desired_version <- NA
    }
    cops_registry_upsert_asset(upd, con)
  }
  cops_agent_update_journal(job_id, state, detail, con,
                            error_code = error_code)
  invisible(TRUE)
}

#' Build the jobs-table mirror record for one update_jobs row — shared
#' by the live mirror write and the parent-recovery resync so both paths
#' emit identical rows.  `job` is one update_jobs row (as.list) joined
#' to assets for the display target.
.cops_agent_update_journal_rec <- function(job, state, detail = "",
                                           error_code = NULL,
                                           finished_at = NULL) {
  target <- cops_or_dash(job$inventory_name,
    cops_or_dash(job$os_hostname, job$asset_id))
  prog <- switch(as.character(state),
    QUEUED = 0.05, DISPATCHED = 0.15, ACCEPTED = 0.25,
    DOWNLOADING = 0.45, INSTALLING = 0.65, RESTARTING = 0.8,
    VERIFYING = 0.9, HEARTBEAT_WAITING = 0.95,
    COMPLETED = 1, SUCCESS = 1, 0.5)
  status <- if (state %in% c("COMPLETED", "SUCCESS")) "done"
    else if (state %in% c("FAILED", "UNCONFIRMED", "ROLLED_BACK")) "failed"
    else if (state == "QUEUED") "queued"
    else "running"
  ver <- cops_registry_str(job$desired_version %||% "")
  gid <- cops_registry_str(job$group_id %||% "")
  list(
    id = as.character(job$job_id),
    job_id = as.character(job$job_id),
    request_id = cops_or_dash(
      cops_registry_str(job$request_id %||% ""), as.character(job$job_id)),
    parent_job_id = if (!is.na(gid) && nzchar(gid)) gid else "",
    type = "agent",
    target = target,
    command = sprintf("AGENT UPDATE%s",
                      if (nzchar(ver) && !identical(ver, "latest"))
                        sprintf(" -> %s", ver) else ""),
    actor = cops_or_dash(job$requested_by, ""),
    status = status,
    progress = prog,
    message = if (nzchar(cops_or_dash(error_code, ""))) {
      sprintf("[%s] %s", error_code,
              cops_or_dash(detail, tolower(state)))
    } else {
      cops_or_dash(detail, tolower(state))
    },
    started_at = job$created_at,
    finished_at = finished_at)
}

#' Mirror an update-job state change into the Jobs-tab journal so agent
#' updates appear in the dated job history alongside drains/fetches.
#' Never fails the caller — the registry row remains authoritative — but
#' a mirror failure is logged, not swallowed.
cops_agent_update_journal <- function(job_id, state, detail = "",
                                      con = NULL, error_code = NULL) {
  if (!exists("cops_job_journal_write")) return(invisible(FALSE))
  tryCatch({
    own <- is.null(con)
    if (own) { con <- cops_registry_db(); cops_registry_init(con) }
    on.exit(if (own) cops_registry_close(con))
    job <- cops_registry_query(con,
      paste0("SELECT j.job_id, j.asset_id, j.requested_by, ",
             "j.desired_version, j.request_id, j.parent_id, j.group_id, ",
             "j.attempt, j.created_at, a.inventory_name, a.os_hostname ",
             "FROM update_jobs j LEFT JOIN assets a ON a.asset_id = j.asset_id ",
             "WHERE j.job_id = ?"), list(job_id))
    if (!nrow(job)) return(invisible(FALSE))
    terminal <- state %in% c("COMPLETED", "SUCCESS", "FAILED",
                             "UNCONFIRMED", "ROLLED_BACK")
    rec <- .cops_agent_update_journal_rec(
      as.list(job[1L, , drop = FALSE]), state, detail, error_code,
      finished_at = if (terminal) Sys.time() else NULL)
    cops_job_journal_write(rec)
    gid <- cops_or_dash(rec$parent_job_id, "")
    # Engine-parent rollup: update children dispatched under an
    # agent.update_all job carry group_id = parent job id.  The mirror
    # write above bypasses the engine transition path, so refresh the
    # parent's derived progress/terminal state here — a waiting parent
    # seals the moment its last child lands.  During the dispatching
    # worker's own fanout the parent is deferred: its rollup is flushed
    # per chunk + at loop end instead of per child write.
    if (exists("cops_jobs_parent_refresh", mode = "function") &&
        nzchar(gid) &&
        !(exists("cops_jobs_parent_is_deferred", mode = "function") &&
          cops_jobs_parent_is_deferred(gid))) {
      jcon <- tryCatch(cops_job_db(), error = function(e) NULL)
      if (!is.null(jcon)) {
        tryCatch(cops_jobs_parent_refresh(jcon, gid),
                 error = function(e) NULL)
        tryCatch(DBI::dbDisconnect(jcon), error = function(e) NULL)
      }
    }
  }, error = function(e) {
    message(sprintf("[jobs] update-journal mirror failed for %s (%s): %s",
                    as.character(job_id), as.character(state),
                    conditionMessage(e)))
  })
  invisible(TRUE)
}

#' Rebuild journal-mirror rows in `jobs` for every update_jobs child of
#' one fleet group — the self-heal behind parent-refresh recovery when a
#' terminal-record purge removed mirror rows under a live parent.  The
#' registry ledger is authoritative; INSERT OR REPLACE keyed on job_id
#' makes replay idempotent.  Returns the number of children present.
cops_agent_update_journal_sync <- function(jcon, group_id) {
  if (is.null(jcon) || !inherits(jcon, "SQLiteConnection")) return(0L)
  group_id <- cops_or_dash(group_id, "")
  if (!nzchar(group_id)) return(0L)
  rcon <- cops_registry_db(); cops_registry_init(rcon)
  on.exit(cops_registry_close(rcon))
  rows <- tryCatch(cops_registry_query(rcon, paste0(
      "SELECT j.job_id, j.asset_id, j.requested_by, j.desired_version, ",
      "j.request_id, j.parent_id, j.group_id, j.attempt, j.state, ",
      "j.detail, j.error_code, j.created_at, j.finished_at, ",
      "a.inventory_name, a.os_hostname ",
      "FROM update_jobs j LEFT JOIN assets a ON a.asset_id = j.asset_id ",
      "WHERE j.group_id = ?"), list(group_id)),
    error = function(e) NULL)
  if (is.null(rows) || !nrow(rows)) return(0L)
  terminal <- c("COMPLETED", "SUCCESS", "FAILED", "UNCONFIRMED",
                "ROLLED_BACK")
  for (i in seq_len(nrow(rows))) {
    rec <- .cops_agent_update_journal_rec(
      as.list(rows[i, , drop = FALSE]), rows$state[i],
      rows$detail[i], rows$error_code[i],
      finished_at = if (rows$state[i] %in% terminal)
        rows$finished_at[i] else NULL)
    tryCatch(cops_job_row_write(jcon, rec), error = function(e) NULL)
  }
  nrow(rows)
}

cops_agent_update_jobs <- function(asset_id = NULL, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  if (is.null(asset_id)) {
    cops_registry_query(con,
      "SELECT * FROM update_jobs ORDER BY created_at DESC LIMIT 200")
  } else {
    cops_registry_query(con,
      "SELECT * FROM update_jobs WHERE asset_id = ?
       ORDER BY created_at DESC LIMIT 50", list(asset_id))
  }
}

#' Record the preflight matrix snapshot on a job attempt (evidence for the
#' Job details panel — never fails the caller).
cops_agent_update_job_preflight <- function(job_id, preflight, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  tryCatch(cops_registry_exec(con,
    "UPDATE update_jobs SET preflight_json = ? WHERE job_id = ?",
    list(as.character(jsonlite::toJSON(preflight, auto_unbox = TRUE)),
         job_id)), error = function(e) NULL)
  invisible(TRUE)
}

#' All attempts of one logical update (same parent chain), oldest first.
cops_agent_update_attempts <- function(job_id, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  row <- cops_registry_query(con,
    "SELECT parent_id FROM update_jobs WHERE job_id = ?", list(job_id))
  if (!nrow(row)) return(data.frame())
  parent <- cops_or_dash(row$parent_id[1L], job_id)
  cops_registry_query(con,
    paste0("SELECT * FROM update_jobs WHERE parent_id = ? OR job_id = ? ",
           "ORDER BY attempt ASC, created_at ASC"),
    list(parent, parent))
}


#' Register a published release (release hook entry point — registration
#' only, never a fleet-wide package push).  `state` is the deployability
#' gate: BUILDING -> VALIDATING -> AVAILABLE | FAILED | RETIRED.
cops_agent_release_register <- function(version, channel = "production",
                                        notes = "", registered_by = "",
                                        state = "AVAILABLE") {
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  # One update channel — releases are always registered on production.
  channel <- "production"
  cops_registry_exec(con,
    "INSERT INTO releases (version, channel, notes, state, registered_by,
                           registered_at)
     VALUES (?, ?, ?, ?, ?, ?)
     ON CONFLICT(version) DO UPDATE SET channel = excluded.channel,
       notes = excluded.notes, state = excluded.state,
       registered_at = excluded.registered_at",
    list(version, channel, notes, state, registered_by,
         cops_registry_now()))
  invisible(version)
}

#' Release/deploy gate for an exact version.  A version is deployable
#' only when the exact wheel exists in the package index AND no
#' registered release row blocks it (BUILDING/VALIDATING/FAILED/RETIRED).
#' Unregistered versions (dev wheels) are gated purely by artifact
#' presence.  Returns list(ok, version, reason, error_code).
cops_agent_release_available <- function(version) {
  want <- cops_registry_str(version %||% "")
  if (is.na(want) || !nzchar(want) || identical(want, "latest")) {
    return(list(ok = FALSE, version = want, error_code = "INVALID_VERSION",
                reason = "an exact version is required"))
  }
  pkg_dir <- file.path(
    Sys.getenv("COPS_AGENT_REPO_DIR", "/var/lib/cops/agent-repo"),
    "pypi", "packages")
  whl <- basename(Sys.glob(file.path(
    pkg_dir, sprintf("cops_agent-%s-*.whl", want))))
  if (!length(whl)) {
    return(list(ok = FALSE, version = want,
                error_code = "PACKAGE_RELEASE_UNAVAILABLE",
                reason = sprintf("no cops_agent %s wheel in the package index",
                                 want)))
  }
  rel <- tryCatch({
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    cops_registry_query(con,
      "SELECT state FROM releases WHERE version = ?", list(want))
  }, error = function(e) data.frame())
  if (is.data.frame(rel) && nrow(rel)) {
    st <- cops_or_dash(rel$state[1L], "AVAILABLE")
    if (!identical(st, "AVAILABLE")) {
      return(list(ok = FALSE, version = want,
                  error_code = "PACKAGE_RELEASE_UNAVAILABLE",
                  reason = sprintf("release %s is %s — only AVAILABLE releases deploy",
                                   want, st)))
    }
  }
  list(ok = TRUE, version = want, error_code = NA_character_,
       reason = "", wheel = whl[1L])
}

cops_agent_releases <- function(con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cops_registry_query(con,
    "SELECT * FROM releases ORDER BY registered_at DESC")
}

#' Active (non-terminal) update job for an asset + desired version — the
#' server-side operation lock behind agent.update idempotency.
if (!exists("AGENT_UPDATE_TERMINAL"))
  AGENT_UPDATE_TERMINAL <- c("COMPLETED", "SUCCESS", "FAILED", "UNCONFIRMED",
                             "ROLLED_BACK", "CANCELLED")
cops_agent_update_active_job <- function(asset_id, desired_version = NULL,
                                         con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  jobs <- cops_agent_update_jobs(asset_id, con = con)
  if (!is.data.frame(jobs) || !nrow(jobs)) return(NULL)
  open <- jobs[!jobs$state %in% AGENT_UPDATE_TERMINAL, , drop = FALSE]
  if (!nrow(open)) return(NULL)
  if (!is.null(desired_version)) {
    want <- as.character(desired_version)
    keep <- cops_registry_str(open$desired_version) == want
    if (identical(want, "latest"))
      keep <- keep | cops_registry_str(open$desired_version) == "latest"
    open <- open[!is.na(keep) & keep, , drop = FALSE]
  }
  if (!nrow(open)) return(NULL)
  as.list(open[1L, , drop = FALSE])
}

# ---------------------------------------------------------------------------
# Bootstrap sessions — the ONE-command fresh-node install.
#
# A bst-* token is a single-purpose, single-use capability minted per
# bootstrap session.  It is cryptographically random, stored
# SHA-256-hashed, TTL-bound, scoped to exactly one install job, and
# consumed the moment enrollment succeeds.  It is NOT a repo key and NOT
# an enrollment token: the only things it authorizes are (a) one
# credential claim for its own job — which mints short-lived, job-scoped
# repo-* + enr-* credentials server-side — and (b) progress posts against
# that same job.  The token lives only inside the POST
# /api/v1/bootstrap/begin response body — it never appears in the
# operator-facing install command; the underlying credentials never leave
# the node<->edge channel.
# ---------------------------------------------------------------------------

#' Install-job stage list (ordered) — the Jobs detail timeline for
#' type=agent.install renders these with done/active/pending marks.
COPS_AGENT_INSTALL_STAGES <- c(
  "WAITING_FOR_NODE", "BOOTSTRAP_STARTED", "TRUST_VERIFIED",
  "NETWORK_VALIDATING", "NETWORK_SELECTED",
  "PROFILE_DETECTING", "PROFILE_DETECTED", "PROFILE_UNASSIGNED",
  "PREFLIGHT_COMPLETE", "PACKAGES_INSTALLING", "PACKAGES_INSTALLED",
  "ENROLLING", "CERTIFICATE_ISSUED", "SERVICES_CONFIGURED",
  "SERVICES_STARTED", "HEARTBEAT_WAITING", "VERIFYING", "COMPLETED")

cops_agent_install_stage_progress <- function(stage) {
  i <- match(toupper(stage %||% ""), COPS_AGENT_INSTALL_STAGES)
  if (is.na(i)) return(NA_real_)
  # WAITING_FOR_NODE ~3%, each later stage advances evenly to 100%.
  round(((i - 1) / (length(COPS_AGENT_INSTALL_STAGES) - 1)) * 100) / 100 +
    if (i == 1L) 0.03 else 0
}

#' Mint a bootstrap token bound to one install job.  Raw token returned
#' once; only the SHA-256 lands in the registry.
cops_agent_bootstrap_create <- function(job_id, role = "", asset_id = "",
                                        hostname = "", version = "",
                                        created_by = "", ttl_sec = 900L) {
  raw <- paste0("bst-", sodium::bin2hex(sodium::random(24)))
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  now <- as.numeric(Sys.time())
  ttl_sec <- suppressWarnings(as.numeric(ttl_sec))
  if (is.na(ttl_sec) || ttl_sec < 60) ttl_sec <- 900
  exp <- format(as.POSIXct(now + ttl_sec, origin = "1970-01-01",
                           tz = "UTC"), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cops_registry_exec(con,
    "INSERT INTO bootstrap_tokens
       (token_hash, job_id, asset_id, hostname, role, agent_version,
        created_by, created_at, expires_at, consumed)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)",
    list(cops_registry_sha256(raw), job_id,
         if (nzchar(asset_id %||% "")) asset_id else NA_character_,
         if (nzchar(hostname %||% "")) hostname else NA_character_,
         role, version, created_by,
         format(as.POSIXct(now, origin = "1970-01-01", tz = "UTC"),
                "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
         exp))
  list(token = raw, expires_at = exp, expires_in = as.integer(ttl_sec))
}

#' Load the bootstrap row for a raw token ("" fields normalized).
cops_agent_bootstrap_row <- function(token, con = NULL) {
  token <- trimws(as.character(token %||% ""))
  if (!grepl("^bst-[0-9a-f]{20,}$", token)) return(NULL)
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  df <- cops_registry_query(con,
    "SELECT * FROM bootstrap_tokens WHERE token_hash = ?",
    list(cops_registry_sha256(token)))
  if (!nrow(df)) return(NULL)
  as.list(df[1L, ])
}

cops_agent_bootstrap_expired <- function(row) {
  exp <- cops_registry_str(row$expires_at)
  if (is.na(exp) || !nzchar(exp)) return(FALSE)
  e <- as.POSIXct(exp, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  !is.na(e) && Sys.time() > e
}

#' Move an install job to a stage.  Writes through the shared Jobs
#' journal so the Jobs tab shows the stage/progress without any agent
#' having existed yet.  `status` stays in the jobs vocabulary
#' (queued/running/done/failed); `state` carries the install stage.
cops_agent_install_job_stage <- function(job_id, stage, message = "",
                                         error_code = "", hostname = "",
                                         extra_log = "") {
  stage <- toupper(stage %||% "")
  if (!(stage %in% c(COPS_AGENT_INSTALL_STAGES, "FAILED"))) return(FALSE)
  jobs <- cops_job_history(500L)
  hit <- Filter(function(j)
    identical(as.character(j$job_id %||% j$id), as.character(job_id)),
    jobs)
  if (!length(hit)) return(FALSE)
  job <- hit[[1L]]
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  status <- switch(stage,
    FAILED = "failed", COMPLETED = "done",
    WAITING_FOR_NODE = "queued", "running")
  prog <- cops_agent_install_stage_progress(stage)
  if (is.na(prog)) prog <- as.numeric(job$progress %||% 0)
  log_line <- paste(now, stage, if (nzchar(message)) paste0("— ", message),
                    if (nzchar(extra_log)) extra_log)
  job$status <- status
  job$state <- stage
  job$progress <- prog
  if (nzchar(message)) job$message <- message
  if (nzchar(error_code)) job$error_code <- error_code
  if (nzchar(hostname) && !nzchar(cops_or_dash(job$target, "")))
    job$target <- hostname
  if (nzchar(hostname) &&
      !identical(cops_or_dash(job$target, ""), hostname))
    job$target <- hostname
  job$log <- paste(c(cops_or_dash(job$log, ""), log_line), collapse = "\n")
  job$updated_at <- now
  if (status %in% c("done", "failed")) job$finished_at <- now
  isTRUE(cops_job_journal_write(job)$ok)
}

#' Stale-job sweep for rows the engine lease reaper cannot see.
#' agent.install rows are NODE-DRIVEN — they carry a stage in `state`
#' and no worker lease; a node that dies mid-install leaves the journal
#' 'running' forever.  Legacy journal rows of other types can likewise
#' be stuck 'running' with lease_until NULL/empty — the lease reaper's
#' `lease_until != ''` predicate can never match those.  This sweep
#' seals rows whose last update is older than the timeout: install
#' stages become failed/INSTALL_TIMEOUT, a stale WAITING_FOR_NODE
#' becomes failed/TOKEN_EXPIRED (its bootstrap token expired
#' unclaimed), other leaseless running rows become failed/STALE_JOB.
#' Queued non-install rows are untouched — waiting is honest.
#' Returns the number of rows sealed.
cops_stale_jobs_reap <- function(con = NULL) {
  own <- is.null(con)
  if (own) con <- cops_job_db()
  on.exit(if (own) DBI::dbDisconnect(con))
  stale_sec <- suppressWarnings(as.integer(
    Sys.getenv("COPS_AGENT_INSTALL_STALE_SEC", "7200")))
  if (!is.finite(stale_sec) || stale_sec < 300) stale_sec <- 7200L
  wait_sec <- suppressWarnings(as.integer(
    Sys.getenv("COPS_AGENT_INSTALL_WAIT_SEC", "1800")))
  if (!is.finite(wait_sec) || wait_sec < 300) wait_sec <- 1800L
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cutoff_run <- format(Sys.time() - stale_sec,
                       "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cutoff_wait <- format(Sys.time() - wait_sec,
                        "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  # Two stale classes: (a) node-driven agent.install stage rows — no
  # worker lease by design; (b) legacy journal rows of ANY type stuck
  # 'running' with no lease_until — the engine lease reaper's predicate
  # can never match a NULL lease, so a dead writer leaves them forever.
  # Queued non-install rows are left alone: waiting is honest, not dead.
  stale <- cops_registry_query(con, paste0(
    "SELECT job_id, type, state, substr(updated_at,1,19) AS upd FROM jobs ",
    "WHERE status IN ('queued','running') AND (",
    "  (type = 'agent.install' AND (",
    "    (state = 'WAITING_FOR_NODE' AND substr(updated_at,1,19) < ?) OR",
    "    (state != 'WAITING_FOR_NODE' AND substr(updated_at,1,19) < ?))) OR",
    "  (status = 'running' AND (lease_until IS NULL OR lease_until = '') ",
    "   AND substr(updated_at,1,19) < ?))"),
    list(cutoff_wait, cutoff_run, cutoff_run))
  if (is.null(stale) || !nrow(stale)) return(0L)
  n <- 0L
  failed <- 0L
  for (i in seq_len(nrow(stale))) {
    jid <- cops_registry_str(stale$job_id[i])
    stg <- cops_registry_str(stale$state[i])
    install <- identical(cops_registry_str(stale$type[i]), "agent.install")
    waiting <- install && identical(stg, "WAITING_FOR_NODE")
    msg <- if (waiting)
      "bootstrap token expired unclaimed — generate a new command"
    else if (install)
      sprintf("no stage update for >%ds — install presumed dead at %s",
              stale_sec, stg)
    else sprintf("no lease and no update for >%ds — job presumed dead",
                 stale_sec)
    err <- if (waiting) "TOKEN_EXPIRED"
           else if (install) "INSTALL_TIMEOUT" else "STALE_JOB"
    ok <- tryCatch(cops_registry_exec(con, paste0(
      "UPDATE jobs SET status = 'failed', state = 'FAILED', ",
      "message = ?, error_code = ?, updated_at = ?, finished_at = ?, ",
      "log = COALESCE(log,'') || ? WHERE job_id = ? AND status != 'failed'"),
      list(msg, err, now, now, paste0("\n", now, " FAILED — ", msg), jid)),
      error = function(e) {
        cops_swallow_log(sprintf("stale-job reaper UPDATE for job %s", jid), e)
        FALSE
      })
    if (isTRUE(ok > 0)) n <- n + 1L else failed <- failed + 1L
  }
  if (failed > 0L)
    message(sprintf("[jobs] stale-job reaper: %d reaped, %d UPDATE(s) failed",
                    n, failed))
  n
}

#' Redeem a bootstrap token for install credentials (edge claim call).
#' Mints a short-lived repo key + a single-use enr-* scoped to this job.
#' Re-claim while still unconsumed returns fresh creds (operator re-ran
#' the command mid-install); after consumption the claim reports
#' already_completed with the bound agent_id.
cops_agent_bootstrap_claim <- function(token, network = NULL) {
  row <- cops_agent_bootstrap_row(token)
  if (is.null(row)) {
    return(list(ok = FALSE, error = list(
      status = "invalid_bootstrap_token",
      message = "unknown bootstrap token")))
  }
  if (isTRUE(as.integer(row$consumed %||% 0) == 1L)) {
    return(list(ok = FALSE, error = list(
      status = "already_completed",
      message = "this bootstrap already completed"),
      data = list(agent_id = cops_registry_str(row$agent_id))))
  }
  if (cops_agent_bootstrap_expired(row)) {
    # The installer can never bind this token — journal the expiry on the
    # job here or it would hang in WAITING_FOR_NODE forever.
    cops_agent_install_job_stage(
      cops_registry_str(row$job_id), "FAILED",
      "bootstrap token expired — generate a new command",
      error_code = "TOKEN_EXPIRED")
    return(list(ok = FALSE, error = list(
      status = "bootstrap_expired",
      message = "bootstrap token expired — generate a new command")))
  }
  job_id <- cops_registry_str(row$job_id)
  # Short-lived creds bounded by the bootstrap's own remaining window —
  # the minted material cannot outlive the session that justified it.
  exp <- as.POSIXct(cops_registry_str(row$expires_at),
                    format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  ttl <- if (is.na(exp)) 600L else
    max(60L, as.integer(difftime(exp, Sys.time(), units = "secs")))
  role <- cops_registry_str(row$role)
  rk <- cops_repo_key_create(
    note = paste0("bootstrap:", job_id), created_by = "agent-bootstrap",
    ttl_sec = ttl)
  et <- cops_agent_enroll_token_create(
    profile = if (nzchar(role) && !identical(role, "auto")) role else "auto",
    created_by = "agent-bootstrap", ttl_sec = ttl,
    note = paste0("bootstrap:", job_id), max_uses = 1L,
    bootstrap_job = job_id)
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cops_registry_exec(con,
    "UPDATE bootstrap_tokens SET claimed_at = ?, enr_token_hash = ?,
        repo_key_hash = ? WHERE token_hash = ?",
    list(now, cops_registry_sha256(et$token),
         cops_registry_sha256(rk$key), cops_registry_sha256(token)))
  cops_agent_install_job_stage(
    job_id, "BOOTSTRAP_STARTED",
    "Bootstrap token claimed on node; scoped credentials issued")
  # Journal the node's management-network selection — an honest record
  # of which interface/source the install rides on (or why selection
  # failed).  Route facts are mutable metadata, never identity.
  if (is.list(network) && length(network)) {
    if (isTRUE(network$ok)) {
      # The proven path: interface + source + the connect-verified edge
      # address (edge_ip), with MTU and measured latency when probed.
      cops_agent_install_job_stage(
        job_id, "NETWORK_SELECTED", sprintf(
          "%s src=%s net=%s -> %s%s%s",
          cops_or_dash(network$interface, "?"),
          cops_or_dash(network$source_ip, "?"),
          cops_or_dash(network$network_cidr, "?"),
          cops_or_dash(network$edge_ip %||% network$mgmt_ip, "?"),
          if (length(network$mtu) &&
              nzchar(cops_registry_str(network$mtu)))
            sprintf(" mtu=%s", cops_registry_str(network$mtu)) else "",
          if (length(network$latency_ms) &&
              nzchar(cops_registry_str(network$latency_ms)))
            sprintf(" %sms", cops_registry_str(network$latency_ms))
          else ""))
    } else {
      cops_agent_install_job_stage(
        job_id, "NETWORK_VALIDATING", sprintf(
          "management selection reported %s for %s",
          cops_or_dash(network$error, "unknown"),
          cops_or_dash(network$mgmt_ip, "?")))
    }
  }
  # Wheel paths for the pinned version — no-DNS installs fetch these by
  # curl --resolve + pip --no-index (both packages are stdlib-only).
  wheels <- cops_agent_install_wheels(cops_registry_str(row$agent_version))
  list(ok = TRUE, data = list(
    job_id = job_id, repo_key = rk$key, enroll_token = et$token,
    version = cops_registry_str(row$agent_version),
    role = role,
    wheels = wheels,
    edge = cops_agent_edge_display(),
    ca_fingerprint = cops_agent_ca_fingerprint(),
    expires_at = cops_registry_str(row$expires_at)))
}

#' Wheel paths (repo-relative) for the pinned install version — used by
#' the no-DNS install path which fetches wheels directly via
#' curl --resolve instead of the pip index.
cops_agent_install_wheels <- function(version) {
  if (!nzchar(cops_or_dash(version, ""))) return(list())
  pkg_dir <- file.path(
    Sys.getenv("COPS_AGENT_REPO_DIR", "/var/lib/cops/agent-repo"),
    "pypi", "packages")
  out <- list()
  for (pkg in c("cops_agent", "cops_updater")) {
    pat <- file.path(pkg_dir, sprintf("%s-%s-*.whl", pkg, version))
    hit <- basename(Sys.glob(pat))
    if (length(hit)) {
      out[[pkg]] <- file.path("packages", hit[1L])
      next
    }
    # Normalized form: 1.1.0.dev16 vs 1.1.0-0.dev16 wheel naming
    alt <- sub("\\.dev(\\d+)$", "-0.dev\\1", version)
    hit <- basename(Sys.glob(
      file.path(pkg_dir, sprintf("%s-%s-*.whl", pkg, alt))))
    if (length(hit)) out[[pkg]] <- file.path("packages", hit[1L])
  }
  out
}

#' Node-side stage report.  The bst token authorizes ONLY its own job —
#' a token naming a different job_id in the URL is rejected.  Progress is
#' accepted until the job reaches a terminal state or the token expires;
#' consumption blocks new claims, not the job's own completion report.
cops_agent_bootstrap_progress <- function(token, job_id, stage,
                                          message = "", error_code = "",
                                          hostname = "") {
  row <- cops_agent_bootstrap_row(token)
  if (is.null(row)) {
    return(list(ok = FALSE, error = list(
      status = "invalid_bootstrap_token",
      message = "unknown bootstrap token")))
  }
  if (!identical(cops_registry_str(row$job_id),
                 as.character(job_id %||% ""))) {
    return(list(ok = FALSE, error = list(
      status = "wrong_job",
      message = "bootstrap token is not scoped to this job")))
  }
  if (cops_agent_bootstrap_expired(row)) {
    return(list(ok = FALSE, error = list(
      status = "bootstrap_expired", message = "token expired")))
  }
  stage <- toupper(as.character(stage %||% ""))
  if (!(stage %in% c(COPS_AGENT_INSTALL_STAGES, "FAILED"))) {
    return(list(ok = FALSE, error = list(
      status = "unknown_stage", message = "unrecognized install stage")))
  }
  ok <- cops_agent_install_job_stage(
    row$job_id, stage, message = message, error_code = error_code,
    hostname = hostname)
  if (!ok) {
    return(list(ok = FALSE, error = list(
      status = "job_not_found", message = "install job missing")))
  }
  list(ok = TRUE, data = list(job_id = row$job_id, stage = stage))
}

#' Consume the bootstrap session on successful enrollment.  Called from
#' cops_agent_enroll() when the spent enr-* carries bootstrap_job — binds
#' job -> agent_id -> asset_id and marks the token unusable for further
#' claims.
cops_agent_bootstrap_bind <- function(job_id, agent_id, asset_id,
                                      hostname = "") {
  job_id <- cops_registry_str(job_id)
  if (is.na(job_id) || !nzchar(job_id)) return(invisible(FALSE))
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  n <- cops_registry_exec(con,
    "UPDATE bootstrap_tokens SET consumed = 1, used_at = ?,
        agent_id = ?, asset_id = ? WHERE job_id = ? AND consumed = 0",
    list(cops_registry_now(), agent_id, asset_id, job_id))
  if (isTRUE(n > 0)) {
    cops_agent_install_job_stage(
      job_id, "CERTIFICATE_ISSUED",
      sprintf("Enrolled as %s (asset %s)", agent_id, asset_id),
      hostname = hostname)
  }
  invisible(isTRUE(n > 0))
}

#' Agent CA as single-line base64 PEM — returned by POST
#' /api/v1/bootstrap/begin (and substituted into the served install
#' script as __COPS_CA_B64__) so the installer can establish trust for
#' the HTTPS transition.  Public bootstrap material — also served
#' unauthenticated at /api/v1/agents/ca — trusted only after the
#' published fingerprint matches.
cops_agent_ca_b64 <- function() {
  ca <- tryCatch(cops_agent_ca_paths(), error = function(e) NULL)
  if (is.null(ca) || !file.exists(ca$ca_crt)) return("")
  res <- exec_local_bash(sprintf(
    "openssl base64 -A -in %s 2>/dev/null", shQuote(ca$ca_crt)))
  b64 <- gsub("[^A-Za-z0-9+/=]", "", cops_or_dash(res$stdout, ""))
  if (nzchar(b64)) b64 else ""
}


#' The management IP operators connect through.  Precedence: a literal
#' IP in the configured mgmt edge URL, then site mgmt_ip, then local
#' resolution of the mgmt name (the management host resolves itself).
cops_mgmt_ip <- function() {
  edge <- cops_agent_edge_display()
  host <- sub(":.*$", "", sub("^https?://", "", sub("/+$", "", edge)))
  host <- trimws(sub("^\\[|\\]$", "", host))
  if (grepl("^\\d+\\.\\d+\\.\\d+\\.\\d+$", host)) return(host)
  ip <- trimws(cops_or_dash(
    tryCatch(cops_site()$mgmt_ip, error = function(e) ""), ""))
  if (!nzchar(ip))
    ip <- trimws(cops_or_dash(Sys.getenv("COPS_MGMT_IP", ""), ""))
  if (!nzchar(ip) && nzchar(host) && !grepl("[<>]", host)) {
    res <- exec_local_bash(sprintf(
      "getent ahostsv4 %s 2>/dev/null | awk '{print $1; exit}'",
      shQuote(host)))
    cand <- trimws(cops_or_dash(res$stdout, ""))
    if (grepl("^\\d+\\.\\d+\\.\\d+\\.\\d+$", cand)) ip <- cand
  }
  ip
}

#' The simple operator install commands — the ONLY surface Agent
#' Management renders for fresh installs.  Plain HTTP on the approved
#' management network: the first fetch carries no credential; the served
#' installer opens its enrollment session with
#' POST /api/v1/bootstrap/begin, receives the agent CA + a job-scoped
#' session token, then switches to the CA-verified HTTPS channel for the
#' claim, packages, enrollment, heartbeats and every later call.  After
#' enrollment the agent is HTTPS/mTLS only — HTTP is never a transport.
#' No bst-*/repo-*/enr-*/CA-fingerprint ever appears in a rendered
#' command — credentials are minted inside the session, never pasted.
cops_agent_install_commands <- function() {
  edge <- cops_agent_edge_display()
  hp <- sub("^https?://", "", sub("/+$", "", edge))
  host <- sub(":.*$", "", hp)
  port <- sub("^[^:]*:?", "", hp)
  if (!nzchar(port)) port <- "3836"
  ip <- cops_mgmt_ip()
  host_line <- sprintf(
    "curl -fsSL http://%s:%s/cops-agent.sh", host, port)
  ip_line <- if (nzchar(ip) && !identical(ip, host)) sprintf(
    "curl -fsSL http://%s:%s/cops-agent.sh", ip, port) else ""
  list(
    # ONE line for every node: fetch by name first, fall back to the
    # management IP when the name does not resolve.  The braces make the
    # fallback feed the same pipe — a failed first curl (DNS-less node)
    # can never deliver an empty script to bash.
    hostname = if (nzchar(ip_line)) sprintf(
      "{ %s || %s; } | sudo bash", host_line, ip_line)
    else sprintf("%s | sudo bash", host_line),
    # No-DNS installs fetch the SAME installer by IP — the first GET is
    # HTTP so no TLS hostname verification is involved; the installer
    # learns the canonical mgmt name/IP from the served placeholders and
    # the bootstrap-begin response, then runs HTTPS from there.  On a
    # node where the management name does not resolve at all the
    # installer also appends a tagged /etc/hosts record pinned to the
    # proven edge address.
    direct_ip = if (nzchar(ip)) sprintf(
      "curl -fsSL http://%s:%s/cops-agent.sh | sudo bash",
      ip, port) else "",
    edge_https = edge, mgmt_ip = ip,
    version = cops_agent_install_version())
}

#' Render the copy/paste install command for the requested mode.  The
#' commands carry no credential; the bootstrap session is created by the
#' installer/API protocol after the script starts (bootstrap-begin).
#' Modes:  hostname  — http://<mgmt-host>:<port>/cops-agent.sh
#'         resolve/direct-ip — http://<mgmt-ip>:<port>/cops-agent.sh
#'         (the HTTP first fetch needs no SAN/hostname check; the
#'         installer derives the verified HTTPS endpoint itself).
cops_agent_install_command <- function(mode = "hostname") {
  cmds <- cops_agent_install_commands()
  mode <- match.arg(as.character(mode),
                    c("hostname", "resolve", "direct-ip"))
  cmd <- if (identical(mode, "hostname")) cmds$hostname else cmds$direct_ip
  if (!nzchar(cmd)) {
    return(list(ok = FALSE, mode = mode,
      message = paste0("No management IP is configured — cannot build ",
                       "the no-DNS command. Set site mgmt_ip or ",
                       "COPS_MGMT_IP."), ip = cmds$mgmt_ip))
  }
  list(ok = TRUE, mode = mode, command = cmd, ip = cmds$mgmt_ip)
}

#' Pre-register an expected install: journal a WAITING_FOR_NODE job so the
#' operator sees the pending install before the node runs the command.
#' The bootstrap session itself is created node-side at begin time.
cops_agent_install_begin <- function(role = "auto", hostname = "",
                                     asset_id = "", actor = "",
                                     mode = "hostname") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$agent.enroll)) {
    return(list(ok = FALSE, error = list(
      status = "forbidden",
      message = "Permission denied: agent.enroll")))
  }
  hostname <- trimws(cops_or_dash(hostname, ""))
  if (nzchar(hostname) &&
      !grepl("^[A-Za-z0-9._-]{1,64}$", hostname)) {
    return(list(ok = FALSE, error = list(
      status = "invalid_hostname", message = "bad hostname")))
  }
  version <- cops_agent_install_version()
  job_id <- paste0("inst-", sodium::bin2hex(sodium::random(6)))
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  wr <- cops_job_journal_write(list(
    id = job_id, job_id = job_id, request_id = job_id,
    idempotency_key = cops_job_idem_key("agent.install", job_id),
    type = "agent.install",
    target = if (nzchar(hostname)) hostname else "(fresh node)",
    command = "install.sh (http bootstrap)",
    actor = actor, requested_by = actor,
    status = "queued", state = "WAITING_FOR_NODE",
    progress = cops_agent_install_stage_progress("WAITING_FOR_NODE"),
    message = "Waiting for node — run the install command on the node",
    created_at = now, started_at = now, updated_at = now,
    log = paste(now, "WAITING_FOR_NODE — install command registered")))
  if (!isTRUE(wr$ok)) {
    return(list(ok = FALSE, error = list(
      status = "journal_failure",
      message = wr$error %||% "job journal write failed")))
  }
  cmd <- cops_agent_install_command(mode = mode)
  data <- list(
    job_id = job_id, request_id = job_id,
    mode = mode,
    command = if (isTRUE(cmd$ok)) cmd$command else "",
    command_error = if (!isTRUE(cmd$ok)) cmd$message else "",
    command_ok = isTRUE(cmd$ok),
    mgmt_ip = cmd$ip %||% "",
    version = version, role = role,
    edge = cops_agent_edge_display())
  list(ok = TRUE, data = data)
}

#' Open a node-initiated install session (edge POST
#' /api/v1/bootstrap/begin).  The edge has already applied the
#' management-network + rate gates — this function is the session
#' factory: it binds (or creates) the install job and mints the
#' short-lived bootstrap token that rides in the RESPONSE BODY — never
#' in a URL, shell history, or proxy log.
#'
#' Job binding: a WAITING_FOR_NODE install job pre-registered for this
#' hostname is reused (same job lineage); other open install jobs for
#' the same hostname are superseded so a re-run never leaves zombies.
cops_agent_bootstrap_begin <- function(hostname = "", source_ip = "",
                                       role = "auto", network = NULL) {
  hostname <- trimws(cops_or_dash(hostname, ""))
  if (nzchar(hostname) &&
      !grepl("^[A-Za-z0-9._-]{1,64}$", hostname)) {
    return(list(ok = FALSE, error = list(
      status = "invalid_hostname", message = "bad hostname")))
  }
  profiles <- if (exists("COPS_AGENT_PROFILES")) COPS_AGENT_PROFILES else
    c("auto", "gpu", "cpu", "smp",
      "cluster-head", "cluster-login", "management", "controller",
      "dtn", "storage", "oob")
  if (!(role %in% profiles)) role <- "auto"
  version <- cops_agent_install_version()
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

  # Node-initiated installs are unattributed by default — the rendered
  # command carries no credential or signature.  The one attribution
  # channel is server-side: a WAITING_FOR_NODE job pre-registered by an
  # operator (cops_agent_install_begin) carries their username and the
  # node's begin claims it below.
  job_actor <- "agent-bootstrap"
  installed_by <- ""

  # Bind or create the install job.  Any open (non-terminal) install job
  # for this hostname is eligible — a re-run mid-install supersedes the
  # earlier session on the same job lineage rather than forking a zombie.
  job_id <- ""
  if (nzchar(hostname)) {
    jobs <- cops_job_history(500L)
    open <- Filter(function(j)
      identical(cops_or_dash(j$type, ""), "agent.install") &&
        !(tolower(cops_or_dash(j$status, "")) %in%
          c("done", "failed", "timeout", "cancelled")),
      jobs)
    same_host <- Filter(function(j)
      identical(tolower(cops_or_dash(j$target, "")),
                tolower(hostname)), open)
    if (length(same_host)) {
      # Reuse the oldest waiting job for this node — keeps one lineage.
      ord <- order(vapply(same_host, function(j)
        cops_or_dash(j$created_at, ""), character(1)))
      claimed <- same_host[[ord[1L]]]
      job_id <- cops_or_dash(claimed$job_id %||% claimed$id, "")
      # A pre-registered install names its operator; a node-opened job
      # names the service principal.  Service accounts never count as
      # installer attribution.
      reg_by <- cops_or_dash(claimed$requested_by %||% claimed$actor, "")
      if (nzchar(reg_by) &&
          !grepl("^(agent-bootstrap|service:)", reg_by))
        installed_by <- reg_by
      # Supersede any other waiting jobs for the same hostname.
      for (j in same_host[-ord[1L]]) {
        jid <- cops_or_dash(j$job_id %||% j$id, "")
        if (nzchar(jid))
          cops_agent_install_job_stage(jid, "FAILED",
            "superseded by a new bootstrap session",
            error_code = "SUPERSEDED")
      }
    }
  }
  if (!nzchar(job_id)) {
    job_id <- paste0("inst-", sodium::bin2hex(sodium::random(6)))
    wr <- cops_job_journal_write(list(
      id = job_id, job_id = job_id, request_id = job_id,
      idempotency_key = cops_job_idem_key("agent.install", job_id),
      type = "agent.install",
      target = if (nzchar(hostname)) hostname else "(fresh node)",
      command = "install.sh (http bootstrap)",
      actor = job_actor, requested_by = job_actor,
      status = "queued", state = "WAITING_FOR_NODE",
      progress = cops_agent_install_stage_progress("WAITING_FOR_NODE"),
      message = "Bootstrap session opened by node",
      created_at = now, started_at = now, updated_at = now,
      log = paste(now, "WAITING_FOR_NODE — node-initiated session")))
    if (!isTRUE(wr$ok)) {
      return(list(ok = FALSE, error = list(
        status = "journal_failure",
        message = wr$error %||% "job journal write failed")))
    }
  }
  # One live session per job: retire any earlier tokens before minting.
  con <- cops_registry_db(); cops_registry_init(con)
  cops_registry_exec(con,
    "UPDATE bootstrap_tokens SET consumed = 1, used_at = COALESCE(used_at, ?)
     WHERE job_id = ? AND consumed = 0",
    list(cops_registry_now(), job_id))
  cops_registry_close(con)
  bst <- cops_agent_bootstrap_create(
    job_id, role = role, hostname = hostname,
    version = version,
    created_by = if (nzchar(installed_by)) installed_by else job_actor,
    ttl_sec = 1800L)
  cops_agent_install_job_stage(
    job_id, "BOOTSTRAP_STARTED",
    paste0(sprintf("bootstrap session opened from %s",
                   if (nzchar(source_ip)) source_ip else "node"),
           if (nzchar(installed_by))
             sprintf(" — claimed install registered by %s", installed_by)
           else ""),
    hostname = hostname)
  # Network facts ride the journal too — the Job shows which interface
  # the node selected (or why selection failed).
  if (is.list(network) && length(network)) {
    if (isTRUE(network$ok)) {
      # The proven path: interface + source + the connect-verified edge
      # address (edge_ip), with MTU and measured latency when probed.
      cops_agent_install_job_stage(
        job_id, "NETWORK_SELECTED", sprintf(
          "%s src=%s net=%s -> %s%s%s",
          cops_or_dash(network$interface, "?"),
          cops_or_dash(network$source_ip, "?"),
          cops_or_dash(network$network_cidr, "?"),
          cops_or_dash(network$edge_ip %||% network$mgmt_ip, "?"),
          if (length(network$mtu) &&
              nzchar(cops_registry_str(network$mtu)))
            sprintf(" mtu=%s", cops_registry_str(network$mtu)) else "",
          if (length(network$latency_ms) &&
              nzchar(cops_registry_str(network$latency_ms)))
            sprintf(" %sms", cops_registry_str(network$latency_ms))
          else ""))
    } else {
      cops_agent_install_job_stage(
        job_id, "NETWORK_VALIDATING", sprintf(
          "management selection reported %s for %s",
          cops_or_dash(network$error, "unknown"),
          cops_or_dash(network$mgmt_ip, "?")))
    }
  }
  site <- tryCatch(cops_site(), error = function(e) NULL)
  list(ok = TRUE, data = list(
    job_id = job_id, token = bst$token,
    expires_at = bst$expires_at, expires_in = bst$expires_in,
    version = version, role = role,
    installed_by = installed_by,
    edge = cops_agent_edge_display(),
    ca_b64 = cops_agent_ca_b64(),
    ca_fingerprint = cops_agent_ca_fingerprint(),
    mgmt = list(
      name = cops_or_dash(site$mgmt, ""),
      domain = cops_or_dash(site$mgmt_priv_domain, ""),
      ip = cops_mgmt_ip())))
}

#' Retry a terminal install job: SAME job lineage, NEW bootstrap token.
#' A consumed/expired token is never reused.
cops_agent_install_retry <- function(job_id, actor = "") {
  jobs <- cops_job_history(500L)
  hit <- Filter(function(j)
    identical(as.character(j$job_id %||% j$id), as.character(job_id)) &&
      identical(as.character(j$type), "agent.install"), jobs)
  if (!length(hit)) {
    return(list(ok = FALSE, error = list(
      status = "job_not_found", message = "install job not found")))
  }
  job <- hit[[1L]]
  if (!(tolower(cops_or_dash(job$status, "")) %in%
        c("failed", "timeout", "cancelled"))) {
    return(list(ok = FALSE, error = list(
      status = "not_terminal",
      message = "only failed/expired install jobs can be retried")))
  }
  con <- cops_registry_db(); cops_registry_init(con)
  on.exit(cops_registry_close(con))
  old <- cops_registry_query(con,
    "SELECT * FROM bootstrap_tokens WHERE job_id = ? ORDER BY created_at
     DESC", list(job_id))
  role <- if (nrow(old)) cops_registry_str(old$role[1L]) else "auto"
  hostname <- if (nrow(old)) cops_registry_str(old$hostname[1L]) else ""
  asset_id <- if (nrow(old)) cops_registry_str(old$asset_id[1L]) else ""
  version <- cops_agent_install_version()
  # A retry retires every previous token for the job — a job can never
  # have two live bootstrap credentials racing the same install.
  cops_registry_exec(con,
    "UPDATE bootstrap_tokens SET consumed = 1, used_at = COALESCE(used_at, ?)
     WHERE job_id = ? AND consumed = 0",
    list(cops_registry_now(), job_id))
  attempt <- sum(old$job_id == job_id) + 1L
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  job$request_id <- paste0(job_id, "-r", attempt)
  job$status <- "queued"; job$state <- "WAITING_FOR_NODE"
  job$progress <- cops_agent_install_stage_progress("WAITING_FOR_NODE")
  job$message <- sprintf(
    "Retry %d — waiting for node; re-run the install command", attempt)
  job$error_code <- ""; job$exit_code <- ""; job$finished_at <- ""
  job$updated_at <- now
  job$log <- paste(c(cops_or_dash(job$log, ""),
    paste(now, sprintf("WAITING_FOR_NODE — retry %d, re-armed",
                       attempt))), collapse = "\n")
  wr <- cops_job_journal_write(job)
  if (!isTRUE(wr$ok)) {
    return(list(ok = FALSE, error = list(
      status = "journal_failure",
      message = wr$error %||% "job journal write failed")))
  }
  # No token rides the command anymore — the node's own bootstrap-begin
  # call re-opens the session and binds to this re-armed job by hostname.
  cmd <- cops_agent_install_command()
  list(ok = TRUE, data = list(
    job_id = job_id, request_id = job$request_id, attempt = attempt,
    command = if (isTRUE(cmd$ok)) cmd$command else "",
    version = version, role = role))
}

# --- Manual group assignment ----------------------------------------------
# Operator-assigned group membership ("baremetal", chassis groups, custom).
# Writes `assets.cluster` + the per-row `inventory_rows.cluster` projection.
# The live-sync upsert only fills `cluster` when the cell is EMPTY
# (identity_registry.R asset upsert), so a manual assignment survives
# collector refreshes; clearing ("") hands authority back to agent/Slurm.
cops_agent_set_group <- function(asset_id, group, actor = "operator") {
  aid <- trimws(cops_or_dash(asset_id, ""))
  if (!nzchar(aid)) return(list(ok = FALSE, error = "missing asset_id"))
  grp <- trimws(cops_or_dash(group, ""))
  if (nchar(grp) > 64L || grepl("[^A-Za-z0-9._-]", grp))
    return(list(ok = FALSE,
                error = "group must be 1-64 chars: letters, digits, '.', '_', '-'"))
  con <- tryCatch({ c <- cops_registry_db(); cops_registry_init(c); c },
                  error = function(e) NULL)
  if (is.null(con)) return(list(ok = FALSE, error = "registry unavailable"))
  on.exit(cops_registry_close(con), add = TRUE)
  tryCatch(DBI::dbExecute(con, "PRAGMA busy_timeout = 60000"),
           error = function(e) NULL)
  found <- cops_registry_query(con,
    "SELECT asset_id FROM assets WHERE asset_id = ? LIMIT 1",
    list(aid))
  if (!nrow(found)) return(list(ok = FALSE, error = paste0("unmatched: ", aid)))
  now <- cops_registry_now()
  # `''` not NULL — the fill-empty collector guard checks nzchar() either
  # way, and a NULL param breaks dbBind's parameter-length check.
  cops_registry_exec(con,
    "UPDATE assets SET cluster = ?, updated_at = ? WHERE asset_id = ?",
    list(grp, now, aid))
  tryCatch(cops_registry_exec(con,
    "UPDATE inventory_rows SET cluster = ? WHERE asset_id = ?",
    list(grp, aid)), error = function(e) NULL)
  tryCatch(cops_audit_log("group_assign",
    actor = actor, resource = aid, result = "success",
    detail = if (nzchar(grp)) grp else "(unassigned)"), error = function(e) NULL)
  list(ok = TRUE, asset_id = aid, group = grp)
}

#' Group vocabulary for assignment pickers — the SAME entries the
#' Hardware chassis groups table renders (clusters.json), labelled by
#' public_name and keyed by the internal `name` that joins node$cluster
#' to the group record.  Groups already assigned on assets but not yet
#' configured follow, labelled by their raw name.
cops_group_choices <- function() {
  cfg <- tryCatch(cops_load_clusters(), error = function(e) NULL)
  cls <- cfg$clusters %||% list()
  vals <- vapply(cls, function(cl) cops_or_dash(cl$name, ""), character(1))
  labs <- vapply(cls, function(cl) cops_or_dash(cl$public_name, ""),
                 character(1))
  keep <- nzchar(vals)
  vals <- vals[keep]; labs <- labs[keep]
  names(vals) <- ifelse(nzchar(labs), labs, vals)
  in_use <- setdiff(tryCatch(cops_asset_clusters(),
                             error = function(e) character(0)), vals)
  c(vals, sort(in_use))
}

#' Resolve an asset's group state by hostname — used by the layout modal
#' to show the current assignment and to key the write on save.
cops_asset_group_lookup <- function(hostname, con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- tryCatch({ c <- cops_registry_db(); cops_registry_init(c); c },
                    error = function(e) NULL)
    if (is.null(con)) return(list(asset_id = "", cluster = ""))
  }
  on.exit(if (own) cops_registry_close(con), add = TRUE)
  hn <- trimws(cops_or_dash(hostname, ""))
  df <- tryCatch(cops_registry_query(con,
    "SELECT asset_id, COALESCE(cluster,'') cluster FROM assets
      WHERE canonical_hostname = ? OR inventory_name = ?
         OR os_hostname = ? OR agent_id = ?
      ORDER BY updated_at DESC LIMIT 1",
    list(hn, hn, hn, hn)), error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(list(asset_id = "", cluster = ""))
  list(asset_id = as.character(df$asset_id[1L]),
       cluster = as.character(df$cluster[1L]))
}

#' Batch group assignment — patch-assign a set of assets to a group.
#' Per-asset failures are collected, never silently dropped.
cops_group_assign_apply <- function(member_ids, group, actor = "operator") {
  ids <- unique(trimws(c(member_ids %||% character(0))))
  ids <- ids[nzchar(ids)]
  if (!length(ids)) return(list(ok = FALSE, error = "no members selected"))
  ok <- 0L; errs <- character(0)
  for (aid in ids) {
    r <- cops_agent_set_group(aid, group, actor = actor)
    if (isTRUE(r$ok)) ok <- ok + 1L
    else errs <- c(errs, sprintf("%s: %s", aid, cops_or_dash(r$error, "?")))
  }
  list(ok = ok > 0L || !length(errs), assigned = ok,
       failed = length(errs), errors = errs)
}
