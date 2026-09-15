#!/usr/bin/env Rscript
# tests/test-agent-transport.R — Target Agent transport fail-closed contract.
#
# Exercises the real bin/cops-collect-http subprocess with a fake `curl`
# shim on PATH, proving:
#   * requests are verified-HTTPS only — no http:// URL is ever attempted
#   * missing Agent CA fails closed BEFORE any request (agent_ca_unavailable)
#   * missing mgmt client cert/key fails closed (management_identity_unavailable)
#   * pending/unknown nodes produce enrollment_pending / identity_unresolved
#     without any network I/O
#   * TLS failure, SAN mismatch, timeout, refused map to their error codes
#   * failure records carry source="agent", never "http"
#   * no ssh_target= is sent in agent requests
#   * COPS_AGENT_* env names are canonical; COPS_EXPORTER_* is fallback only

repo <- getwd()

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

tmp <- tempfile("cops-agent-transport-")
dir.create(tmp, recursive = TRUE)
raw_dir <- file.path(tmp, "raw")
dir.create(raw_dir)
ca_dir <- file.path(tmp, "agent-ca")
dir.create(ca_dir)
# Fixture trust material — contents are never parsed because the curl shim
# stands in for the network; presence/absence is what fail-closed checks.
writeLines("fixture-ca", file.path(ca_dir, "ca.crt"))
writeLines("fixture-cert", file.path(ca_dir, "cops-mgmt.crt"))
writeLines("fixture-key", file.path(ca_dir, "cops-mgmt.key"))

# --- fake curl shim ----------------------------------------------------------
# Records every invocation; behavior is keyed off the URL hostname so each
# failure class is reproducible without touching the network.
bin_dir <- file.path(tmp, "bin")
dir.create(bin_dir)
shim <- c(
  "#!/bin/sh",
  "echo \"CURLCALL $*\" >> \"$COPS_FAKE_CURL_LOG\"",
  "out=\"\"; url=\"\"",
  "prev=\"\"",
  "for a in \"$@\"; do",
  "  if [ \"$prev\" = \"-o\" ]; then out=\"$a\"; fi",
  "  prev=\"$a\"",
  "  case \"$a\" in http*://*) url=\"$a\";; esac",
  "done",
  "host=$(echo \"$url\" | sed -e 's|^[a-z]*://||' -e 's|:.*||')",
  "case \"$host\" in",
  "  goodnode) echo '{}' > \"$out\"; exit 0;;",
  "  tlsnode) echo 'curl: (60) SSL certificate problem: unable to get local issuer certificate' >&2; exit 60;;",
  "  sannode) echo \"curl: (51) SSL: no alternative certificate subject name matches target host name\" >&2; exit 51;;",
  "  deadnode) echo 'curl: (7) Failed to connect to deadnode port 3835: Connection refused' >&2; exit 7;;",
  "  slownode) echo 'curl: (28) Connection timed out after 5000 milliseconds' >&2; exit 28;;",
  "  *) echo 'curl: (7) Failed to connect' >&2; exit 7;;",
  "esac")
writeLines(shim, file.path(bin_dir, "curl"))
Sys.chmod(file.path(bin_dir, "curl"), mode = "0755")

curl_log <- file.path(tmp, "curl.log")

run_collector <- function(tsv_rows, extra_env = character(0), with_ca = TRUE,
                          with_client = TRUE) {
  tsv <- tempfile("nodes-", tmpdir = tmp, fileext = ".tsv")
  writeLines(tsv_rows, tsv)
  rd <- tempfile("raw-", tmpdir = tmp)
  dir.create(rd)
  if (file.exists(curl_log)) file.remove(curl_log)
  env <- c(
    sprintf("PATH=%s:%s", bin_dir, Sys.getenv("PATH")),
    sprintf("COPS_FAKE_CURL_LOG=%s", curl_log),
    sprintf("COPS_AGENT_CA=%s", if (with_ca) file.path(ca_dir, "ca.crt") else file.path(tmp, "no-ca.crt")),
    sprintf("COPS_AGENT_MGMT_CERT=%s", if (with_client) file.path(ca_dir, "cops-mgmt.crt") else file.path(tmp, "no.crt")),
    sprintf("COPS_AGENT_MGMT_KEY=%s", if (with_client) file.path(ca_dir, "cops-mgmt.key") else file.path(tmp, "no.key")),
    extra_env)
  out <- system2("python3", c(file.path(repo, "bin", "cops-collect-http"),
                              shQuote(tsv), shQuote(rd), "4", "3835"),
                 env = env, stdout = TRUE, stderr = TRUE)
  list(rc = attr(out, "status") %||% 0L,
       out = paste(out, collapse = "\n"),
       calls = if (file.exists(curl_log)) readLines(curl_log) else character(0),
       raw = rd)
}

missing_rec <- function(rd, host) {
  f <- file.path(rd, paste0(host, ".missing"))
  if (!file.exists(f)) return(NULL)
  jsonlite::fromJSON(f, simplifyVector = FALSE)
}

# --- 1. happy path: verified HTTPS, agent provenance, no ssh_target ----------
r <- run_collector("goodnode\tgoodnode\tcpu\tenrolled")
expect_equal(r$rc, 0L, "enrolled node collection succeeds")
expect(file.exists(file.path(r$raw, "goodnode.json")),
       "successful fetch wrote the raw record")
expect(length(r$calls) == 1L, "exactly one request for one enrolled alias")
expect(grepl("https://goodnode:3835/", r$calls, fixed = TRUE),
       "request URL is https")
expect(!any(grepl("http://", r$calls, fixed = TRUE)),
       "no http:// URL is ever attempted")
expect(!any(grepl("ssh_target", r$calls, fixed = TRUE)),
       "ssh_target is not sent in agent requests")
expect(any(grepl("--cacert", r$calls, fixed = TRUE)) &&
       any(grepl("--cert", r$calls, fixed = TRUE)),
       "CA validation + mgmt client identity are both on the wire")

# --- 2. missing CA fails closed before any request ---------------------------
r <- run_collector("goodnode\tgoodnode\tcpu\tenrolled", with_ca = FALSE)
expect(r$rc != 0L, "missing CA exits nonzero")
expect(length(r$calls) == 0L, "missing CA: zero network requests issued")
rec <- missing_rec(r$raw, "goodnode")
expect_equal(rec$source, "agent", "failure record source is agent")
expect_equal(rec$error_code, "agent_ca_unavailable",
             "missing CA -> agent_ca_unavailable")

# --- 3. missing management identity fails closed ------------------------------
r <- run_collector("goodnode\tgoodnode\tcpu\tenrolled", with_client = FALSE)
expect(r$rc != 0L, "missing mgmt identity exits nonzero")
expect(length(r$calls) == 0L, "missing mgmt cert: zero network requests issued")
expect_equal(missing_rec(r$raw, "goodnode")$error_code,
             "management_identity_unavailable",
             "missing mgmt cert -> management_identity_unavailable")

# --- 4-5. pending / unknown nodes never touch the network ---------------------
r <- run_collector(c("pendnode\tpendnode\tcpu\tpending",
                     "ghostnode\tghostnode\tcpu\tunknown"))
expect(length(r$calls) == 0L, "pending/unknown nodes produce no requests")
expect_equal(missing_rec(r$raw, "pendnode")$error_code, "enrollment_pending",
             "pending asset -> enrollment_pending")
expect_equal(missing_rec(r$raw, "ghostnode")$error_code, "identity_unresolved",
             "unresolved asset -> identity_unresolved")

# --- 6-9. per-class failure codes, no transport downgrade ----------------------
r <- run_collector(c("tlsnode\ttlsnode\tcpu\tenrolled",
                     "sannode\tsannode\tcpu\tenrolled",
                     "deadnode\tdeadnode\tcpu\tenrolled",
                     "slownode\tslownode\tcpu\tenrolled"))
expect_equal(missing_rec(r$raw, "tlsnode")$error_code, "tls_verification_failed",
             "CA verify failure -> tls_verification_failed")
expect_equal(missing_rec(r$raw, "sannode")$error_code, "certificate_name_mismatch",
             "SAN mismatch -> certificate_name_mismatch")
expect_equal(missing_rec(r$raw, "deadnode")$error_code, "agent_unreachable",
             "connection refused -> agent_unreachable")
expect_equal(missing_rec(r$raw, "slownode")$error_code, "connection_timeout",
             "timeout -> connection_timeout")
for (rec_host in c("tlsnode", "sannode", "deadnode", "slownode")) {
  expect_equal(missing_rec(r$raw, rec_host)$source, "agent",
               paste(rec_host, "record source is agent"))
}
expect(!any(grepl("http://", r$calls, fixed = TRUE)),
       "no failure triggered an http:// retry")

# --- 12-13. canonical env names win; legacy is fallback only -------------------
r <- run_collector("goodnode\tgoodnode\tcpu\tenrolled",
                   extra_env = c("COPS_AGENT_TIMEOUT=111",
                                 "COPS_EXPORTER_TIMEOUT=222"))
expect(any(grepl("--max-time 111", r$calls, fixed = TRUE)),
       "COPS_AGENT_TIMEOUT wins over COPS_EXPORTER_TIMEOUT")
r <- run_collector("goodnode\tgoodnode\tcpu\tenrolled",
                   extra_env = "COPS_EXPORTER_TIMEOUT=222")
expect(any(grepl("--max-time 222", r$calls, fixed = TRUE)),
       "COPS_EXPORTER_TIMEOUT still works as deprecated fallback")
r <- run_collector("goodnode\tgoodnode\tcpu\tenrolled",
                   extra_env = c("COPS_AGENT_PORT=4999"))
# argv port wins over env — rerun without the positional port to test env.
tsv <- tempfile("nodes-", tmpdir = tmp, fileext = ".tsv")
writeLines("goodnode\tgoodnode\tcpu\tenrolled", tsv)
if (file.exists(curl_log)) file.remove(curl_log)
system2("python3", c(file.path(repo, "bin", "cops-collect-http"),
                     shQuote(tsv), shQuote(r$raw), "4"),
        env = c(sprintf("PATH=%s:%s", bin_dir, Sys.getenv("PATH")),
                sprintf("COPS_FAKE_CURL_LOG=%s", curl_log),
                sprintf("COPS_AGENT_CA=%s", file.path(ca_dir, "ca.crt")),
                sprintf("COPS_AGENT_MGMT_CERT=%s", file.path(ca_dir, "cops-mgmt.crt")),
                sprintf("COPS_AGENT_MGMT_KEY=%s", file.path(ca_dir, "cops-mgmt.key")),
                "COPS_AGENT_PORT=4999"),
        stdout = TRUE, stderr = TRUE)
calls <- if (file.exists(curl_log)) readLines(curl_log) else character(0)
expect(any(grepl("https://goodnode:4999/", calls, fixed = TRUE)),
       "COPS_AGENT_PORT env is honored when no positional port is given")

cat("agent transport fail-closed tests: OK\n")
