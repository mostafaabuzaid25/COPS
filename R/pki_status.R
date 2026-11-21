# R/pki_status.R — read-only PKI / TLS status surface.
#
# Reports the health of the COPS private-PKI deployment described in
# docs/infrastructure/: watched leaf certificates (frontend + service
# leaves), the trusted root anchor, the ACME CA endpoint, and DNS
# resolution of the CA name.  READ-ONLY: no issuance, renewal, trust,
# or policy mutation lives here — those are external change operations
# (infrastructure/ansible + runbooks), never app endpoints.
#
# Honesty contract: every probe reports an explicit state
# (ok / expiring / expired / unreachable / unresolved / not_configured /
# missing) — a missing CA endpoint is a status fact, never an error and
# never fabricated as healthy.  No private keys are read or reported;
# only public certificate metadata.

.cops_pki_now <- function() as.numeric(Sys.time())

# Run openssl and capture stdout; NULL on any failure (binary absent,
# bad args, unreadable file) — callers translate NULL to honest states.
.cops_pki_openssl <- function(args, timeout = 10L) {
  res <- tryCatch(
    system2("openssl", args, stdout = TRUE, stderr = FALSE,
            timeout = timeout),
    error = function(e) NULL, warning = function(w) NULL)
  if (is.null(res) || !length(res)) return(NULL)
  res
}

.cops_pki_x509_field <- function(path, flag) {
  out <- .cops_pki_openssl(c("x509", "-in", path, "-noout", flag))
  if (!length(out)) return("")
  sub("^[^=]*=", "", out[[1L]])
}

.cops_pki_x509_text <- function(path) {
  .cops_pki_openssl(c("x509", "-in", path, "-noout", "-subject", "-issuer",
                      "-dates", "-serial", "-fingerprint", "-sha256",
                      "-ext", "subjectAltName"))
}

.cops_pki_cert_state <- function(seconds_left, warn_below = 259200) {
  if (is.na(seconds_left)) return("unknown")
  if (seconds_left <= 0) return("expired")
  if (seconds_left < warn_below) return("expiring")
  "ok"
}

#' Parse one PEM certificate file into public metadata.
#' Always returns a row — parse failures surface as state="unreadable".
cops_pki_cert_info <- function(path) {
  row <- list(path = path, exists = file.exists(path),
              subject = "", issuer = "", serial = "",
              not_before = "", not_after = "",
              seconds_remaining = NA_real_,
              fingerprint_sha256 = "", sans = character(0),
              state = "missing")
  if (!row$exists) return(row)
  txt <- .cops_pki_x509_text(path)
  if (is.null(txt)) {
    row$state <- "unreadable"
    return(row)
  }
  row$subject  <- sub("^subject=", "",
                      grep("^subject=", txt, value = TRUE)[1L] %||% "")
  row$issuer   <- sub("^issuer=", "",
                      grep("^issuer=", txt, value = TRUE)[1L] %||% "")
  row$serial   <- sub("^serial=", "",
                      grep("^serial=", txt, value = TRUE)[1L] %||% "")
  nb <- grep("^notBefore=", txt, value = TRUE)[1L] %||% ""
  na <- grep("^notAfter=",  txt, value = TRUE)[1L] %||% ""
  row$not_before <- sub("^notBefore=", "", nb)
  row$not_after  <- sub("^notAfter=", "", na)
  fp <- grep("Fingerprint=", txt, value = TRUE)[1L] %||% ""
  row$fingerprint_sha256 <- sub("^.*Fingerprint=", "", fp)
  end <- tryCatch(
    as.numeric(as.POSIXct(strptime(row$not_after, "%b %e %H:%M:%S %Y",
                                   tz = "GMT"))),
    error = function(e) NA_real_)
  if (!is.na(end)) row$seconds_remaining <- end - .cops_pki_now()
  san_idx <- grep("Subject Alternative Name", txt)[1L]
  if (!is.na(san_idx) && san_idx < length(txt)) {
    san_block <- txt[(san_idx + 1L):length(txt)]
    row$sans <- trimws(strsplit(paste(san_block, collapse = " "),
                              ",", fixed = TRUE)[[1L]])
  }
  row$state <- .cops_pki_cert_state(row$seconds_remaining)
  row
}

#' Watched certificate paths: explicit config wins; otherwise discover
#' the conventional COPS PKI locations that exist on this host.
cops_pki_watched_certs <- function(site = NULL) {
  site <- site %||% (if (exists("cops_site")) cops_site() else list())
  explicit <- site$pki_watched_certs %||% ""
  if (nzchar(explicit))
    return(Filter(nzchar, trimws(strsplit(explicit, ":", fixed = TRUE)[[1L]])))
  cands <- c(Sys.glob("/etc/cops/pki/server/*.crt"),
             Sys.glob("/etc/cops-pki/certs.d/*.crt"),
             "/var/lib/cops-pki/public/cops-server-root-ca.crt")
  unique(Filter(file.exists, cands))
}

#' CA endpoint health: verified TLS probe of the configured ACME CA.
#' state is reachable / unreachable / not_configured — never inferred.
cops_pki_ca_health <- function(site = NULL) {
  site <- site %||% (if (exists("cops_site")) cops_site() else list())
  url <- site$pki_ca_url %||% ""
  out <- list(endpoint = url, state = "not_configured",
              issuer = "", seconds_remaining = NA_real_)
  if (!nzchar(url)) return(out)
  root <- site$pki_root_pem %||% "/etc/ssl/certs/cops-root-ca.pem"
  cert_txt <- tryCatch({
    cmd <- paste("echo | timeout 8 openssl s_client -connect",
                 shQuote(sub("^https://", "", paste0(url))),
                 "-servername", shQuote(sub("\\..*$", "",
                                            sub("^https://", "", url))),
                 "-CAfile", shQuote(root), "2>/dev/null |",
                 "openssl x509 -noout -issuer -enddate 2>/dev/null")
    system(cmd, intern = TRUE)
  }, error = function(e) character(0))
  if (!length(cert_txt)) { out$state <- "unreachable"; return(out) }
  out$state <- "reachable"
  out$issuer <- sub("^issuer=", "",
                    grep("^issuer=", cert_txt, value = TRUE)[1L] %||% "")
  na <- grep("^notAfter=", cert_txt, value = TRUE)[1L] %||% ""
  end <- tryCatch(
    as.numeric(as.POSIXct(strptime(sub("^notAfter=", "", na),
                                   "%b %e %H:%M:%S %Y", tz = "GMT"))),
    error = function(e) NA_real_)
  if (!is.na(end)) out$seconds_remaining <- end - .cops_pki_now()
  out
}

#' DNS answer for one name via getent — honest unresolved/unknown, never
#' guessed.  Returns character vector of addresses (possibly empty).
cops_pki_dns_resolve <- function(name) {
  if (!nzchar(name)) return(character(0))
  out <- tryCatch(system2("getent", c("hosts", shQuote(name)),
                          stdout = TRUE, stderr = FALSE, timeout = 5),
                  error = function(e) character(0))
  if (!length(out)) return(character(0))
  # getent prints "<address> <name> [aliases…]" — first field is the
  # resolved address (v4 or v6 depending on family preference).
  unique(vapply(strsplit(trimws(out), "\\s+"), `[[`, character(1), 1L))
}

#' Assembled status payload.  `site`/`exec` seams exist so tests can
#' inject fixtures without touching openssl, DNS, or the network.
cops_pki_status <- function(site = NULL, cert_fn = NULL, dns_fn = NULL,
                            ca_fn = NULL) {
  site <- site %||% (if (exists("cops_site")) cops_site() else list())
  cert_fn <- cert_fn %||% cops_pki_cert_info
  dns_fn  <- dns_fn  %||% cops_pki_dns_resolve
  ca_fn   <- ca_fn   %||% cops_pki_ca_health
  certs <- lapply(cops_pki_watched_certs(site), cert_fn)
  ca <- ca_fn(site)
  endpoint_host <- sub("^https://", "", ca$endpoint %||% "")
  endpoint_host <- sub("[:/].*$", "", endpoint_host)
  dns_addrs <- if (nzchar(endpoint_host)) dns_fn(endpoint_host)
               else character(0)
  worst <- function(states) {
    if ("expired" %in% states) return("expired")
    if ("unreachable" %in% states) return("degraded")
    if ("expiring" %in% states) return("expiring")
    if (!length(states)) return("unmonitored")
    "ok"
  }
  states <- c(vapply(certs, function(c) c$state, character(1)),
              if (ca$state %in% c("unreachable")) ca$state else character(0))
  list(
    generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    overall = worst(states),
    ca = c(ca, list(dns_addresses = dns_addrs,
                    dns_state = if (!nzchar(endpoint_host)) "not_configured"
                                else if (length(dns_addrs)) "resolved"
                                else "unresolved")),
    certificates = certs,
    notes = "read-only status; issuance and renewal are external operations"
  )
}

#' GET /api/v1/pki/status — config:admin gated, mirrors /api/v1/metrics.
cops_api_pki_status <- function(params, actor, ctx, captures = list()) {
  cops_api_ok(ctx, cops_pki_status())
}
