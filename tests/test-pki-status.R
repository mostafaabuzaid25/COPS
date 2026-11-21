#!/usr/bin/env Rscript
# tests/test-pki-status.R — read-only PKI status surface contract:
# cert parsing, watched-cert discovery, honest states, overall rollup,
# API handler envelope. Fixture certs only — no production paths.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "pki_status.R"))) repo <- getwd()

tmp <- tempfile("cops-pki-status-"); dir.create(tmp)

for (f in c("utils.R", "site.R", "pki_status.R"))
  source(file.path(repo, "R", f))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}

# --- fixture certs (real openssl, temp dir) -------------------------------
mk_cert <- function(cn, days, ca_key = NULL, ca_crt = NULL, subj_extra = "") {
  key <- file.path(tmp, paste0(cn, ".key"))
  crt <- file.path(tmp, paste0(cn, ".crt"))
  csr <- file.path(tmp, paste0(cn, ".csr"))
  ext <- file.path(tmp, paste0(cn, ".ext"))
  stopifnot(system2("openssl", c("genrsa", "-out", shQuote(key), "2048"),
                    stdout = FALSE, stderr = FALSE) == 0)
  writeLines(sprintf("subjectAltName=DNS:%s", cn), ext)
  subj <- sprintf("/O=CWRU/CN=%s%s", cn, subj_extra)
  if (is.null(ca_key)) {
    system2("openssl", c("req", "-x509", "-new", "-key", shQuote(key),
                         "-subj", shQuote(subj), "-days", as.character(days),
                         "-sha256", "-addext",
                         shQuote(sprintf("subjectAltName=DNS:%s", cn)),
                         "-out", shQuote(crt)),
            stdout = FALSE, stderr = FALSE)
  } else {
    system2("openssl", c("req", "-new", "-key", shQuote(key),
                         "-subj", shQuote(subj), "-out", shQuote(csr)),
            stdout = FALSE, stderr = FALSE)
    system2("openssl", c("x509", "-req", "-in", shQuote(csr),
                         "-CA", shQuote(ca_crt), "-CAkey", shQuote(ca_key),
                         "-CAcreateserial", "-days", as.character(days),
                         "-sha256", "-extfile", shQuote(ext),
                         "-out", shQuote(crt)),
            stdout = FALSE, stderr = FALSE)
  }
  crt
}

root_crt <- mk_cert("COPS Root CA", 3650)
stopifnot(file.exists(root_crt))
# Fixture leaf: self-signed for parse tests (chain is covered by the
# openssl fixture suite, not this unit test).
leaf_crt <- mk_cert("app.cops.case.edu", 7)
stale_crt <- mk_cert("old.cops.case.edu", 7)

# --- cert_info parsing ----------------------------------------------------
info <- cops_pki_cert_info(leaf_crt)
expect(info$exists, "cert_info: exists flag")
expect(grepl("app.cops.case.edu", info$subject), "cert_info: subject CN")
expect(nzchar(info$not_after), "cert_info: not_after parsed")
expect(info$seconds_remaining > 6 * 86400, "cert_info: ~7d remaining")
expect_equal(info$state, "ok", "cert_info state")
expect(grepl("app.cops.case.edu", paste(info$sans, collapse = ",")),
       "cert_info: SAN captured")
expect(nzchar(info$fingerprint_sha256), "cert_info: fingerprint")

# Cert with no SAN ext: sans must be empty, never NA/"NA".
nosan <- file.path(tmp, "nosan.crt")
stopifnot(system2("openssl", c("req", "-x509", "-newkey", "rsa:2048",
                               "-keyout", file.path(tmp, "nosan.key"),
                               "-subj", "/CN=nosan", "-days", "2",
                               "-nodes", "-out", shQuote(nosan)),
                  stdout = FALSE, stderr = FALSE) == 0)
ni <- cops_pki_cert_info(nosan)
expect_equal(length(ni$sans), 0L, "no-SAN cert: empty sans vector")
expect(!any(is.na(ni$sans)), "no-SAN cert: no NA sans")

miss <- cops_pki_cert_info(file.path(tmp, "absent.crt"))
expect_equal(miss$state, "missing", "missing cert state")

unr <- file.path(tmp, "garbage.crt"); writeLines("not a cert", unr)
expect_equal(cops_pki_cert_info(unr)$state, "unreadable",
             "unreadable cert state")

# --- watched cert discovery -----------------------------------------------
site <- list(pki_watched_certs = paste(leaf_crt, stale_crt, sep = ":"))
expect_equal(cops_pki_watched_certs(site), c(leaf_crt, stale_crt),
             "explicit watched list honored")
expect(is.character(cops_pki_watched_certs(list(pki_watched_certs = ""))),
       "empty watched list returns character vector")

# --- CA health ------------------------------------------------------------
ca <- cops_pki_ca_health(list(pki_ca_url = ""))
expect_equal(ca$state, "not_configured", "unconfigured CA is honest")

# --- DNS resolve (loopback always resolves) --------------------------------
expect(length(cops_pki_dns_resolve("localhost")) >= 1,
       "localhost resolves")
expect_equal(cops_pki_dns_resolve(""), character(0), "empty name -> empty")

# --- status assembly with injected seams -----------------------------------
st <- cops_pki_status(
  site = list(pki_watched_certs = leaf_crt, pki_ca_url = "",
              pki_root_pem = root_crt),
  ca_fn = function(site) list(endpoint = "", state = "not_configured",
                              issuer = "", seconds_remaining = NA_real_),
  dns_fn = function(name) c("192.0.2.53"))
expect_equal(st$overall, "ok", "status overall ok")
expect_equal(st$ca$dns_state, "not_configured", "dns_state not_configured")
expect_equal(length(st$certificates), 1L, "one watched cert reported")
expect_equal(st$certificates[[1]]$state, "ok", "watched cert ok")

st2 <- cops_pki_status(
  site = list(pki_watched_certs = "", pki_ca_url = "https://ca.cops.case.edu",
              pki_root_pem = root_crt),
  ca_fn = function(site) list(endpoint = "https://ca.cops.case.edu",
                              state = "unreachable", issuer = "",
                              seconds_remaining = NA_real_),
  dns_fn = function(name) c("192.0.2.53"))
expect_equal(st2$overall, "degraded", "unreachable CA -> degraded")
expect_equal(st2$ca$dns_state, "resolved", "ca name resolved")

st3 <- cops_pki_status(
  site = list(pki_watched_certs = "", pki_ca_url = "https://ca.cops.case.edu",
              pki_root_pem = root_crt),
  ca_fn = function(site) list(endpoint = "https://ca.cops.case.edu",
                              state = "reachable",
                              issuer = "CN=COPS Infrastructure Issuing CA",
                              seconds_remaining = 1.5e7),
  dns_fn = function(name) character(0))
expect_equal(st3$ca$dns_state, "unresolved", "no DNS answer -> unresolved")

# --- API handler envelope (stub cops_api_ok) --------------------------------
cops_api_ok <- function(ctx, data, page = NULL, meta_extra = list())
  list(ok = TRUE, data = data,
       meta = c(list(request_id = ctx$request_id), meta_extra))
res <- cops_api_pki_status(list(), actor = "ops", ctx = list(request_id = "t1"))
expect(res$ok, "handler ok envelope")
expect_equal(res$meta$request_id, "t1", "request id propagated")
expect(is.list(res$data$certificates), "certificates list in payload")

# No secrets: output must never contain a private key marker.
expect(!any(grepl("PRIVATE KEY", unlist(st))), "no private key material")

cat("pki status tests: OK\n")
