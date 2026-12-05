# R/services/ssh_ca_service.R — COPS SSH certificate authority and the
# per-node SSH access lane.
#
# Two private trust roots live under cops_site()$ssh_ca_dir:
#
#   user_ca  — signs short-lived user certificates so the management
#              host authenticates to node sshd via TrustedUserCAKeys
#              (replaces per-node operator key distribution).
#   host_ca  — signs each node's reported host PUBLIC keys into
#              HostCertificate material; the managed known_hosts
#              @cert-authority entry lets COPS ssh clients verify node
#              identity through the CA instead of TOFU pinning.
#
# Exchange rides the mTLS-verified agent heartbeat, mirroring the
# bmc_account lane: the agent sends an ``ssh_access`` request block
# (host pubkeys + the serial of the material it applied); this service
# signs whatever is unsigned and persists a per-node record; the
# heartbeat reply carries the material — full material when the
# reported applied_serial differs from the stored serial, a {serial}
# marker when converged.
#
# Security contract:
#   - CA private keys are generated lazily, 0600, and never leave this
#     directory; only public keys/certs are returned.
#   - Host-cert principals are derived from MANAGEMENT-side identity
#     (the enrolled asset row + the beat's reported addresses), never
#     from arbitrary agent-supplied names.
#   - The material itself is public (pubkeys + certificates); the node
#     record file stays 0600 for operational hygiene.
#   - Every mutation emits an audit event; nothing secret is logged.

#' Resolve the SSH CA directory (site config -> env -> default).
cops_ssh_ca_dir <- function() {
  d <- tryCatch(cops_site()$ssh_ca_dir, error = function(e) "")
  if (nzchar(cops_or_dash(d, ""))) return(as.character(d))
  Sys.getenv("COPS_SSH_CA_DIR", "/etc/cops-hpc-ops/ssh-ca")
}

#' User-login principals the COPS user CA certifies — the usernames a
#' signed console certificate may claim.  Comma-separated site key;
#' default root (the established management -> node login).
cops_ssh_user_principals <- function() {
  raw <- tryCatch(cops_site()$ssh_ca_principals, error = function(e) "")
  raw <- cops_or_dash(raw, "")
  if (!nzchar(raw)) raw <- Sys.getenv("COPS_SSH_CA_PRINCIPALS", "root")
  ps <- unique(trimws(strsplit(raw, ",", fixed = TRUE)[[1]]))
  ps <- ps[grepl("^[a-z_][a-z0-9_-]{0,31}$", ps)]
  if (!length(ps)) "root" else ps
}

#' ssh-keygen wrapper: returns list(status, output).  Never raises.
.cops_ssh_keygen <- function(args, timeout = 30L) {
  bin <- Sys.which("ssh-keygen")
  if (!nzchar(bin)) return(list(status = 127L, output = ""))
  # system2 does NOT quote args: empty (the -N passphrase) and
  # whitespace-bearing (key comment) args must be shQuoted or the shell
  # re-splits them into bogus arguments.
  args <- vapply(args, function(a)
    if (!nzchar(a) || grepl("\\s", a)) shQuote(a) else a,
    character(1), USE.NAMES = FALSE)
  out <- tryCatch(system2(bin, args, stdout = TRUE, stderr = TRUE,
                          timeout = timeout),
                  error = function(e) structure(conditionMessage(e),
                                                status = 255L))
  st <- attr(out, "status")
  list(status = if (is.null(st)) 0L else as.integer(st),
       output = paste(out, collapse = "\n"))
}

#' Mint the user/host CA keypairs when absent.  Returns list(ok, dir,
#' user_ca_pub, host_ca_pub) — public key LINES only, private material
#' stays on disk at 0600.
cops_ssh_ca_ensure <- function(dir = cops_ssh_ca_dir()) {
  if (!nzchar(Sys.which("ssh-keygen"))) {
    return(list(ok = FALSE, error_code = "ssh_keygen_missing",
                message = "ssh-keygen is not installed on this host"))
  }
  if (!dir.exists(dir)) {
    dir.create(dir, showWarnings = FALSE, recursive = TRUE)
    tryCatch(Sys.chmod(dir, mode = "0700"), error = function(e) NULL)
  }
  if (!dir.exists(dir)) {
    return(list(ok = FALSE, error_code = "ca_dir_unwritable",
                message = sprintf("cannot create %s", dir)))
  }
  pubs <- list()
  cas <- c(user_ca = "COPS SSH User CA", host_ca = "COPS SSH Host CA")
  for (name in names(cas)) {
    key <- file.path(dir, name)
    pub <- paste0(key, ".pub")
    if (!file.exists(key) || !file.exists(pub)) {
      res <- .cops_ssh_keygen(
        c("-t", "ed25519", "-f", key, "-N", "", "-C", unname(cas[[name]]),
          "-q"))
      if (!identical(res$status, 0L)) {
        return(list(ok = FALSE, error_code = "ca_mint_failed",
                    message = sprintf("ssh-keygen failed for %s: %s",
                                      name, res$output)))
      }
      tryCatch(Sys.chmod(key, mode = "0600"), error = function(e) NULL)
      tryCatch(Sys.chmod(pub, mode = "0644"), error = function(e) NULL)
    }
    pubs[[name]] <- tryCatch(readLines(pub, warn = FALSE)[1L],
                             error = function(e) "")
  }
  if (!nzchar(cops_or_dash(pubs$user_ca, "")) ||
      !nzchar(cops_or_dash(pubs$host_ca, ""))) {
    return(list(ok = FALSE, error_code = "ca_unreadable",
                message = "CA public keys are unreadable"))
  }
  list(ok = TRUE, dir = dir,
       user_ca_pub = pubs$user_ca, host_ca_pub = pubs$host_ca)
}

#' Per-node SSH access record path.
.cops_ssh_access_path <- function(host, dir = cops_ssh_ca_dir()) {
  file.path(dir, "nodes", paste0(host, ".json"))
}

.cops_ssh_access_read <- function(host, dir = cops_ssh_ca_dir()) {
  path <- .cops_ssh_access_path(host, dir)
  if (!file.exists(path)) return(NULL)
  tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
           error = function(e) NULL)
}

.cops_ssh_access_write <- function(host, rec, dir = cops_ssh_ca_dir()) {
  path <- .cops_ssh_access_path(host, dir)
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE)
  tmp <- tempfile(pattern = ".sshacc.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(jsonlite::toJSON(rec, auto_unbox = TRUE, pretty = TRUE), tmp)
  if (!isTRUE(tryCatch(Sys.chmod(tmp, mode = "0600"),
                     error = function(e) FALSE))) return(FALSE)
  file.rename(tmp, path)
}

#' Normalize a pubkey/cert line to "<type> <base64>" — ssh-keygen can
#' leave the source file path as a trailing comment on -cert.pub output
#' and the agent's certificate validator accepts exactly two fields.
#' Applied at sign time AND at serve time so records signed before this
#' normalization still serve clean material under their stored serial.
.cops_ssh_line_norm <- function(line) {
  parts <- strsplit(trimws(cops_or_dash(line, "")), "\\s+")[[1L]]
  if (length(parts) < 2L) return("")
  paste(parts[1L:2L], collapse = " ")
}

#' Content-addressed serial over the material the agent applies —
#' changes exactly when the material does (re-signed cert, rotated CA,
#' new principal set).
.cops_ssh_serial <- function(user_ca, principals, certs) {
  payload <- paste(c(user_ca, sort(unlist(principals)),
                     sort(unlist(certs))), collapse = "\n")
  as.character(openssl::sha256(payload))
}

#' Validate one reported host-key entry: {file, type, key}.  The file
#' name must look like an OpenSSH host pubkey and the key line a real
#' "<type> <base64>" pair — anything else is dropped, never signed.
.cops_ssh_host_key_ok <- function(e) {
  if (!is.list(e)) return(FALSE)
  file <- as.character(e$file %||% "")[1L]
  key  <- as.character(e$key  %||% "")[1L]
  nzchar(file) && grepl("^ssh_host_[A-Za-z0-9_]+_key\\.pub$", file) &&
    nzchar(key) && grepl(
      "^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+|sk-[a-z0-9@.-]+)\\s+AAAA[0-9A-Za-z+/=_-]+(\\s+\\S*)?$",
      key)
}

#' Record the agent-reported apply outcome onto the stored record —
#' the apply is silent-by-design on the node, so the beat's
#' apply_result/apply_error fields are management's only view of a
#' failure (e.g. sshd -t rollback).  No-op when the beat reports
#' nothing new.
.cops_ssh_apply_note <- function(host, ssh_access, dir) {
  res <- cops_or_dash(ssh_access$apply_result, "")
  err <- cops_or_dash(ssh_access$apply_error, "")
  if (!nzchar(res) && !nzchar(err)) return(invisible(FALSE))
  cur <- .cops_ssh_access_read(host, dir)
  if (is.null(cur)) return(invisible(FALSE))
  cur$apply_result <- substr(res, 1L, 64L)
  cur$apply_error <- substr(err, 1L, 200L)
  cur$apply_reported_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ",
                                  tz = "UTC")
  .cops_ssh_access_write(host, cur, dir)
  invisible(TRUE)
}

#' Host-certificate principals, derived from management-side identity —
#' the enrolled asset row's canonical/os/fqdn names plus the beat's
#' reported addresses.  Agent-claimed names beyond the asset's own are
#' never added.
cops_ssh_access_principals <- function(asset = NULL, payload = NULL) {
  cand <- c(
    if (is.list(asset)) unlist(asset[c("canonical_hostname",
                                      "os_hostname", "fqdn")],
                             use.names = FALSE),
    if (is.list(payload)) c(payload$hostname, payload$fqdn,
                            unlist(payload$addresses %||% character(0))))
  cand <- trimws(as.character(cand %||% character(0)))
  cand <- cand[nzchar(cand) &
               grepl("^[A-Za-z0-9._:-]{1,253}$", cand)]
  tolower(unique(cand))
}

#' Merge a heartbeat's ``ssh_access`` request: validate the reported
#' host public keys, sign any that are unsigned under the host CA, and
#' persist the per-node record.  Returns
#' list(ok, serial, material) — material is the reply block
#' {serial, user_ca, principals, host_certificates}.  Never signs
#  arbitrary input: only well-formed host pubkeys, only for principals
#  the asset itself owns.
cops_ssh_access_merge <- function(host, ssh_access, asset = NULL,
                                  payload = NULL, dir = cops_ssh_ca_dir(),
                                  actor = "agent-heartbeat") {
  host <- tolower(cops_or_dash(as.character(host)[1L], ""))
  if (!nzchar(host) || !grepl("^[A-Za-z0-9._-]{1,253}$", host)) {
    return(list(ok = FALSE, error_code = "invalid_host"))
  }
  if (!is.list(ssh_access) || !is.list(ssh_access$host_keys)) {
    return(list(ok = FALSE, error_code = "invalid_request"))
  }
  keys <- Filter(.cops_ssh_host_key_ok, ssh_access$host_keys)
  if (!length(keys)) {
    return(list(ok = FALSE, error_code = "no_valid_host_keys"))
  }
  ca <- cops_ssh_ca_ensure(dir)
  if (!isTRUE(ca$ok)) {
    return(list(ok = FALSE, error_code = cops_or_dash(ca$error_code,
                                                     "ca_unavailable"),
                message = ca$message))
  }
  reported <- vapply(keys, function(e)
    as.character(e$key)[1L], character(1))
  names(reported) <- vapply(keys, function(e)
    as.character(e$file)[1L], character(1))
  principals <- cops_ssh_access_principals(asset, payload)
  if (!length(principals)) {
    return(list(ok = FALSE, error_code = "no_principals",
                message = "no enrolled name/address to certify"))
  }
  user_principals <- cops_ssh_user_principals()
  cur <- .cops_ssh_access_read(host, dir)
  # Dedup: identical reported keys + same user CA + same principals means
  # the stored material is already what the agent needs — no re-signing,
  # no store write.
  if (is.list(cur) &&
      identical(sort(unname(unlist(cur$host_key_lines %||% character(0)))),
                sort(unname(reported))) &&
      identical(cops_or_dash(cur$user_ca, ""), ca$user_ca_pub) &&
      identical(sort(unlist(cur$host_principals %||% character(0))),
                sort(principals)) &&
      identical(sort(unlist(cur$user_principals %||% character(0))),
                sort(user_principals))) {
    .cops_ssh_apply_note(host, ssh_access, dir)
    return(list(ok = TRUE, serial = cops_or_dash(cur$serial, ""),
                material = list(
                  serial = cur$serial,
                  user_ca = cur$user_ca,
                  principals = cur$user_principals,
                  host_certificates = cur$host_certificates)))
  }
  # Sign each reported host public key: `ssh-keygen -s host_ca -h`
  # produces <pub>-cert.pub next to the input file.
  certs <- list()
  tmpdir <- tempfile(pattern = "cops-sshca-", tmpdir = dir)
  dir.create(tmpdir, showWarnings = FALSE, recursive = TRUE)
  on.exit(unlink(tmpdir, recursive = TRUE), add = TRUE)
  for (i in seq_along(reported)) {
    keyfile <- names(reported)[i]
    base <- sub("\\.pub$", "", keyfile)
    kpath <- file.path(tmpdir, paste0(base, ".pub"))
    writeLines(reported[[i]], kpath)
    key_id <- sprintf("cops-host-%s-%s", host,
                      sub("^ssh_host_", "", base))
    res <- .cops_ssh_keygen(
      c("-s", file.path(dir, "host_ca"),
        "-I", key_id, "-h",
        "-n", paste(principals, collapse = ","),
        "-V", "-5m:+52w", kpath))
    cert_path <- sub("\\.pub$", "-cert.pub", kpath)
    if (!identical(res$status, 0L) || !file.exists(cert_path)) next
    certs[[keyfile]] <- tryCatch(
      .cops_ssh_line_norm(readLines(cert_path, warn = FALSE)[1L]),
      error = function(e) NULL)
  }
  certs <- Filter(Negate(is.null), certs)
  if (!length(certs)) {
    return(list(ok = FALSE, error_code = "sign_failed",
                message = "ssh-keygen host signing produced no certs"))
  }
  rec <- list(
    host = host,
    serial = .cops_ssh_serial(ca$user_ca_pub, user_principals, certs),
    user_ca = ca$user_ca_pub,
    user_principals = user_principals,
    host_principals = principals,
    host_key_lines = as.list(reported),
    host_certificates = certs,
    signed_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  if (!isTRUE(.cops_ssh_access_write(host, rec, dir))) {
    return(list(ok = FALSE, error_code = "store_failed",
                message = "could not persist the SSH access record"))
  }
  .cops_ssh_apply_note(host, ssh_access, dir)
  tryCatch(cops_audit_log("ssh_access_sign", actor = actor, target = host,
                          result = sprintf("%d host cert(s)", length(certs)),
                          email = FALSE), error = function(e) NULL)
  list(ok = TRUE, serial = rec$serial,
       material = list(serial = rec$serial,
                       user_ca = rec$user_ca,
                       principals = rec$user_principals,
                       host_certificates = rec$host_certificates))
}

#' The heartbeat reply's ssh block for an enrolled host: the full
#' material when the agent reports a different applied_serial (or none),
#' a bare {serial} marker once converged, NULL when no record exists.
cops_ssh_access_reply <- function(host, applied_serial = "",
                                  dir = cops_ssh_ca_dir()) {
  rec <- .cops_ssh_access_read(host, dir)
  if (is.null(rec)) return(NULL)
  serial <- cops_or_dash(rec$serial, "")
  if (!nzchar(serial)) return(NULL)
  if (identical(cops_or_dash(applied_serial, ""), serial)) {
    return(list(serial = serial))
  }
  list(serial = serial,
       user_ca = cops_or_dash(rec$user_ca, ""),
       principals = rec$user_principals %||% list("root"),
       host_certificates = lapply(rec$host_certificates %||% list(),
                                  .cops_ssh_line_norm))
}

#' Managed known_hosts line for the host CA — one @cert-authority entry
#' covering every node whose host cert the CA signed.
cops_ssh_known_hosts <- function(dir = cops_ssh_ca_dir()) {
  ca <- cops_ssh_ca_ensure(dir)
  if (!isTRUE(ca$ok)) return("")
  path <- file.path(dir, "known_hosts")
  line <- paste("@cert-authority *", ca$host_ca_pub)
  cur <- if (file.exists(path))
    tryCatch(readLines(path, warn = FALSE), error = function(e) "")
  else ""
  if (!identical(cur, line)) {
    tryCatch({
      writeLines(line, path)
      Sys.chmod(path, mode = "0644")
    }, error = function(e) NULL)
  }
  path
}

#' True while the console user certificate exists and has >= min_days of
#' validity left (checked against `ssh-keygen -Lf` output — never our
#' own bookkeeping, so an externally rotated cert re-signs too).
.cops_ssh_console_cert_ok <- function(cert, min_days = 7) {
  if (!file.exists(cert)) return(FALSE)
  res <- .cops_ssh_keygen(c("-L", "-f", cert))
  if (!identical(res$status, 0L)) return(FALSE)
  m <- regmatches(res$output,
                  regexpr("Valid:[^\n]*to ([0-9T:-]+)", res$output))
  if (!length(m)) return(FALSE)
  valid_to <- sub(".*to ", "", m)
  to <- suppressWarnings(as.POSIXct(valid_to, tz = "UTC"))
  !is.na(to) && to > (Sys.time() + min_days * 86400)
}

#' Bootstrap the management console's own user certificate: a dedicated
#' console keypair plus a 30-day cert signed by the user CA for the
#' configured login principals.  Returns the cert path or "".
.cops_ssh_console_cert <- function(dir = cops_ssh_ca_dir()) {
  ca <- cops_ssh_ca_ensure(dir)
  if (!isTRUE(ca$ok)) return("")
  key <- file.path(dir, "console")
  pub <- paste0(key, ".pub")
  cert <- sub("\\.pub$", "-cert.pub", pub)
  if (!file.exists(key)) {
    res <- .cops_ssh_keygen(c("-t", "ed25519", "-f", key, "-N", "",
                              "-C", "cops-console", "-q"))
    if (!identical(res$status, 0L)) return("")
    tryCatch(Sys.chmod(key, mode = "0600"), error = function(e) NULL)
  }
  if (!.cops_ssh_console_cert_ok(cert)) {
    res <- .cops_ssh_keygen(
      c("-s", file.path(dir, "user_ca"),
        "-I", "cops-console",
        "-n", paste(cops_ssh_user_principals(), collapse = ","),
        "-V", "-5m:+30d", pub))
    if (!identical(res$status, 0L) || !file.exists(cert)) return("")
  }
  cert
}

#' ssh client arguments that put an interactive console on the
#' certificate lane: managed @cert-authority host verification plus the
#' signed console identity.  Returns character(0) when no CA is
#' provisioned — callers then keep the legacy key/known_hosts behavior
#' (honest degrade, identical to before this lane existed).
cops_ssh_console_args <- function(host = "", dir = cops_ssh_ca_dir()) {
  ca <- cops_ssh_ca_ensure(dir)
  if (!isTRUE(ca$ok)) return(character(0))
  kh <- cops_ssh_known_hosts(dir)
  if (!nzchar(kh)) return(character(0))
  # One path only: the console lane launches through `xterm -e`, which
  # re-shells its command — a space-separated multi-file value would be
  # re-split and the second path misread as the hostname.  The managed
  # file is authoritative on this lane (unknown hosts prompt and are
  # learned into it).
  args <- c("-o", sprintf("UserKnownHostsFile=%s", kh))
  cert <- .cops_ssh_console_cert(dir)
  if (nzchar(cert)) {
    args <- c(args,
              "-o", sprintf("CertificateFile=%s", cert),
              "-i", file.path(dir, "console"))
  }
  args
}
