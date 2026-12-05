#!/usr/bin/env Rscript
# tests/test-ssh-ca.R — COPS SSH CA + per-node access record contract.
#
# Real ssh-keygen against an isolated CA dir — covers:
#   * cops_ssh_ca_ensure mints user/host CAs at 0600, pubkeys readable
#   * cops_ssh_access_merge signs reported host pubkeys into
#     HostCertificate material keyed by the ENROLLED hostname
#   * principals derive from asset identity + reported addresses only —
#     agent-claimed extras are never certified
#   * the reply converges to a {serial} marker once the agent applies
#   * dedup: an identical re-report returns stored material, no re-sign
#   * malformed input is refused, never signed
#   * console args carry managed @cert-authority verification + cert

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

base <- getwd()
suppressPackageStartupMessages(library(jsonlite))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "services", "ssh_ca_service.R"))

tmp <- tempfile("cops-sshca-"); dir.create(tmp)
ca_dir <- file.path(tmp, "ssh-ca")

.test_env <- new.env()
.test_env$audit <- list()
cops_site <- function() list(ssh_ca_dir = ca_dir, ssh_ca_principals = "")
cops_audit_log <- function(...) {
  .test_env$audit[[length(.test_env$audit) + 1L]] <- list(...)
  invisible(TRUE)
}
Sys.setenv(COPS_SSH_CA_DIR = ca_dir)

# -- CA bootstrap -----------------------------------------------------------

ca <- cops_ssh_ca_ensure(ca_dir)
expect(isTRUE(ca$ok), "CA ensure must succeed in a fresh dir")
expect(grepl("^ssh-ed25519 ", ca$user_ca_pub), "user CA must be ed25519")
expect(grepl("^ssh-ed25519 ", ca$host_ca_pub), "host CA must be ed25519")
priv_mode <- file.mode(file.path(ca_dir, "user_ca"))
expect(priv_mode == as.octmode("600"), "CA private key must be 0600")
# Idempotent: a second ensure returns the same keys.
ca2 <- cops_ssh_ca_ensure(ca_dir)
expect(identical(ca$user_ca_pub, ca2$user_ca_pub),
       "CA keys must be stable across ensure()")

# -- merge: signing ---------------------------------------------------------

# A node host pubkey — mint a throwaway key to stand in for a node's.
node_key <- file.path(tmp, "node_host_key")
invisible(system2("ssh-keygen", c("-t", "ed25519", "-f", node_key,
                                  "-N", "", "-q")))
node_pub <- readLines(paste0(node_key, ".pub"))[1]
ssh_req <- list(applied_serial = "",
                host_keys = list(list(
                  file = "ssh_host_ed25519_key.pub",
                  type = "ssh-ed25519", key = node_pub)))
asset <- list(canonical_hostname = "node12.example.com",
              os_hostname = "node12", fqdn = "node12.example.com")
payload <- list(hostname = "node12", fqdn = "node12.example.com",
                addresses = list("10.0.0.12"))

mg <- cops_ssh_access_merge("node12.example.com", ssh_req,
                            asset = asset, payload = payload, dir = ca_dir)
expect(isTRUE(mg$ok), paste("merge failed:", mg$message))
expect(nzchar(mg$serial), "merge must produce a serial")
expect(identical(mg$material$user_ca, ca$user_ca_pub),
       "material must carry the user CA pubkey")
certs <- mg$material$host_certificates
expect(length(certs) == 1L, "one cert expected for one reported key")
cert <- certs[["ssh_host_ed25519_key.pub"]]
expect(grepl("-cert-v01@openssh.com ", cert),
       "signed material must be an OpenSSH cert")

# Principals: enrolled names + reported addresses only.
pr <- cops_ssh_access_principals(asset, payload)
expect(all(c("node12", "node12.example.com", "10.0.0.12") %in% pr),
       "asset names + reported addresses must be certified")
evil <- cops_ssh_access_principals(
  asset, list(hostname = "node12", fqdn = "node12.example.com",
              addresses = list("10.0.0.12", "attacker'; rm -rf /")))
expect(!any(grepl("[ ';/]", evil)), "hostile strings must never certify")

# The signed cert must be verifiable: -Lf parses, principals inside.
cert_path <- file.path(tmp, "cert.pub"); writeLines(cert, cert_path)
lf <- paste(system2("ssh-keygen", c("-L", "-f", cert_path),
                    stdout = TRUE), collapse = "\n")
expect(grepl("node12.example.com", lf, fixed = TRUE),
       "cert must carry the enrolled principal")
expect(grepl("10.0.0.12", lf, fixed = TRUE),
       "cert must carry the reported address")

# -- record + reply -----------------------------------------------------------

rec <- jsonlite::fromJSON(file.path(ca_dir, "nodes",
                                    "node12.example.com.json"),
                          simplifyVector = FALSE)
expect(identical(rec$host, "node12.example.com"),
       "record must be keyed by the enrolled hostname")
expect(file.mode(file.path(ca_dir, "nodes",
                           "node12.example.com.json")) ==
       as.octmode("600"), "node record must be 0600")

# Unconverged: agent reports a stale/empty applied_serial -> material.
rep <- cops_ssh_access_reply("node12.example.com", "", dir = ca_dir)
expect(!is.null(rep$host_certificates),
       "unconverged reply must carry full material")
expect(identical(rep$serial, mg$serial), "reply serial must match")

# Converged: applied_serial equals stored serial -> bare marker.
rep <- cops_ssh_access_reply("node12.example.com", mg$serial,
                             dir = ca_dir)
expect(is.null(rep$host_certificates) && identical(rep$serial, mg$serial),
       "converged reply must be a bare {serial} marker")

# Unknown node -> NULL, never fabricates.
expect(is.null(cops_ssh_access_reply("ghost", "", dir = ca_dir)),
       "unrecorded host must reply NULL")

# -- dedup + validation -------------------------------------------------------

audit_n <- length(.test_env$audit)
mg2 <- cops_ssh_access_merge("node12.example.com", ssh_req,
                             asset = asset, payload = payload, dir = ca_dir)
expect(isTRUE(mg2$ok) && identical(mg2$serial, mg$serial),
       "identical re-report must dedup to the same serial")
expect(length(.test_env$audit) == audit_n,
       "deduped re-report must not emit an audit event")

# Changed key set -> re-sign -> different serial.
node_key2 <- file.path(tmp, "node_host_key2")
invisible(system2("ssh-keygen", c("-t", "ed25519", "-f", node_key2,
                                  "-N", "", "-q")))
node_pub2 <- readLines(paste0(node_key2, ".pub"))[1]
req2 <- list(applied_serial = mg$serial,
             host_keys = list(list(
               file = "ssh_host_ed25519_key.pub",
               type = "ssh-ed25519", key = node_pub2)))
mg3 <- cops_ssh_access_merge("node12.example.com", req2,
                             asset = asset, payload = payload, dir = ca_dir)
expect(isTRUE(mg3$ok) && !identical(mg3$serial, mg$serial),
       "changed host keys must re-sign to a new serial")

# Refusals: no keys, garbage keys, hostile host name.
expect(!isTRUE(cops_ssh_access_merge(
  "node12.example.com", list(host_keys = list()), dir = ca_dir)$ok),
  "empty key set must refuse")
expect(!isTRUE(cops_ssh_access_merge(
  "node12.example.com",
  list(host_keys = list(list(file = "ssh_host_ed25519_key.pub",
                             type = "ssh-ed25519",
                             key = "not a key"))),
  dir = ca_dir)$ok), "malformed pubkey must refuse")
expect(!isTRUE(cops_ssh_access_merge(
  "../etc", ssh_req, dir = ca_dir)$ok),
  "hostile hostname must refuse")
expect(!isTRUE(cops_ssh_access_merge(
  "node12.example.com", "garbage", dir = ca_dir)$ok),
  "non-list request must refuse")

# -- console args --------------------------------------------------------------

args <- cops_ssh_console_args("node12.example.com", dir = ca_dir)
expect(length(args) > 0, "console args must exist once CA is up")
kh_arg <- args[grepl("UserKnownHostsFile", args)]
expect(grepl("known_hosts", kh_arg), "managed known_hosts must be set")
expect(!any(grepl(" ", args)),
       "no console arg may embed a space (xterm -e re-shells)")
kh <- file.path(ca_dir, "known_hosts")
expect(grepl("^@cert-authority \\* ssh-ed25519",
             readLines(kh)[1]),
       "known_hosts must carry the @cert-authority CA entry")
cert_arg <- args[grepl("CertificateFile", args)]
expect(length(cert_arg) == 1 &&
       grepl("console-cert.pub", cert_arg),
       "console user cert must be offered")
lf <- paste(system2("ssh-keygen",
                    c("-L", "-f", file.path(ca_dir, "console-cert.pub")),
                    stdout = TRUE), collapse = "\n")
expect(grepl("root", lf), "console cert must certify the login principal")

cat("ssh CA tests: OK\n")
