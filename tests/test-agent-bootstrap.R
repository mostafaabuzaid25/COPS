#!/usr/bin/env Rscript

# Bootstrap-token install session tests: mint/hash/expiry/claim/consume/
# progress/job-journal/retry lineage.  Uses a real registry + real jobs
# journal + a real test CA — nothing is mocked at the store layer.

repo <- getwd()
tmp <- tempfile("cops-agent-bootstrap-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_AGENT_CA_DIR = file.path(tmp, "agent-ca"),
           COPS_MGMT_CA_DIR = file.path(tmp, "mgmt-ca"),
           COPS_BASE = repo)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "job_store.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "identity_resolver.R"))
source(file.path(repo, "R", "identity", "identity_correlation.R"))
source(file.path(repo, "R", "identity", "identity_discovery.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "agent_store.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

con <- cops_registry_db(); cops_registry_init(con)

# Seed a fixture agent CA + edge cert so the generated command carries
# the real SPKI pin (the edge embeds it into the served script).
cops_agent_ca_ensure()
edge_crt <- file.path(Sys.getenv("COPS_AGENT_CA_DIR"), "edge.crt")
edge_key <- file.path(Sys.getenv("COPS_AGENT_CA_DIR"), "edge.key")
system2("openssl", c("req", "-x509", "-newkey", "rsa:2048", "-nodes",
                     "-days", "1", "-keyout", edge_key, "-out", edge_crt,
                     "-subj", "/CN=cops-mgmt"),
        stdout = FALSE, stderr = FALSE)

job_for <- function(jid) {
  hit <- Filter(function(j)
    identical(as.character(j$job_id), jid), cops_job_history(500L))
  if (length(hit)) hit[[1L]] else NULL
}

# --- Mint: hashed at rest, bound to job -------------------------------------
b <- cops_agent_install_begin(role = "cpu", hostname = "fresh-node-01",
                              actor = "tester")
expect(isTRUE(b$ok), "install_begin succeeds")
expect(grepl("inst-[0-9a-f]{12}$", b$data$job_id), "job id has inst-<hex> form")
expect(grepl("/cops-agent\\.sh/bst-[0-9a-f]{48}", b$data$command),
       "generated command embeds a bst-* token in the URL path")
expect(!grepl("--insecure", b$data$command),
       "no --insecure anywhere — the edge peer is SPKI-pinned")
expect(grepl("--pinnedpubkey 'sha256//", b$data$command, fixed = TRUE),
       "edge SPKI pin verifies the first fetch before credentials run")
expect(!grepl("-k\\b", b$data$command), "no -k anywhere")
expect(grepl("https://", b$data$command), "installer fetched over HTTPS")

j <- job_for(b$data$job_id)
expect(!is.null(j), "install job journaled")
expect_equal(j$type, "agent.install", "job type is agent.install")
expect_equal(j$status, "queued", "job starts queued")
expect_equal(j$state, "WAITING_FOR_NODE", "job starts WAITING_FOR_NODE")
expect(!grepl("bst-", j$command %||% ""),
       "bootstrap token is not in the journaled command field")

# Token hash stored, raw token never lands in the DB.
tok <- sub('.*/cops-agent\\.sh/(bst-[A-Za-z0-9]+).*', "\\1", b$data$command)
expect(grepl("^bst-", tok), "extracted token from command")
hashes <- cops_registry_query(con, "SELECT token_hash FROM bootstrap_tokens")
expect(!tok %in% hashes$token_hash, "raw token is NOT stored")
expect(cops_registry_sha256(tok) %in% hashes$token_hash,
       "sha256(token) IS stored")

# --- Claim: scoped creds, job advances --------------------------------------
cl <- cops_agent_bootstrap_claim(tok)
expect(isTRUE(cl$ok), "claim succeeds for a live token")
expect(grepl("^repo-", cl$data$repo_key), "claim returns a repo key")
expect(grepl("^enr-", cl$data$enroll_token), "claim returns an enr token")
expect_equal(cl$data$role, "cpu", "claim returns the bound role")
expect_equal(cl$data$job_id, b$data$job_id, "claim binds to its job")
j <- job_for(b$data$job_id)
expect_equal(j$state, "BOOTSTRAP_STARTED", "claim advances job stage")
expect_equal(j$status, "running", "job is running after claim")

# The minted creds are job-scoped: repo key unlocks the index, enr token
# enrolls — and the enr token is single-use.
expect(cops_repo_key_valid(cl$data$repo_key), "minted repo key is live")

# --- Progress: stage transitions + wrong-job guard ---------------------------
p <- cops_agent_bootstrap_progress(tok, b$data$job_id, "TRUST_VERIFIED",
                                   message = "ca verified",
                                   hostname = "fresh-node-01")
expect(isTRUE(p$ok), "progress accepted for bound job+token")
j <- job_for(b$data$job_id)
expect_equal(j$state, "TRUST_VERIFIED", "job state follows stage")
expect_equal(j$target, "fresh-node-01", "hostname binds as job target")
expect(grepl("TRUST_VERIFIED", j$log %||% ""),
         "stage history recorded in job log")

bad <- cops_agent_bootstrap_progress(tok, "inst-deadbeef", "VERIFYING")
expect(!isTRUE(bad$ok) && identical(bad$error$status, "wrong_job"),
       "a bst token cannot post progress to a different job")

bad2 <- cops_agent_bootstrap_progress("bst-deadbeefdeadbeefdeadbeef",
                                      b$data$job_id, "VERIFYING")
expect(!isTRUE(bad2$ok), "unknown token rejected")

for (s in c("PREFLIGHT_COMPLETE", "PACKAGES_INSTALLING",
            "PACKAGES_INSTALLED", "ENROLLING"))
  cops_agent_bootstrap_progress(tok, b$data$job_id, s)

# --- Enroll with the minted enr token: consumes the session ------------------
dir.create(file.path(tmp, "csr"), showWarnings = FALSE)
k <- file.path(tmp, "csr", "n.key"); c <- file.path(tmp, "csr", "n.csr")
system2("openssl", c("req", "-new", "-newkey", "rsa:2048", "-nodes",
                     "-keyout", k, "-out", c, "-subj", "/CN=fresh-node-01"),
        stdout = FALSE, stderr = FALSE)
csr <- paste(readLines(c, warn = FALSE), collapse = "\n")
enr <- cops_agent_enroll(cl$data$enroll_token, csr = csr,
                         profile = "cpu", hostname = "fresh-node-01")
expect(isTRUE(enr$ok), "bootstrap enr token enrolls")
expect(grepl("^agent-", enr$data$agent_id), "agent_id minted")

# Consumption: claim now reports already_completed with the bound agent.
cl2 <- cops_agent_bootstrap_claim(tok)
expect(!isTRUE(cl2$ok) && identical(cl2$error$status, "already_completed"),
       "consumed token cannot claim again")
expect_equal(cl2$data$agent_id, enr$data$agent_id,
             "consumed claim reports the bound agent_id")

# Enroll consumed the single-use enr token too — replay refused.
enr2 <- cops_agent_enroll(cl$data$enroll_token, csr = csr,
                          profile = "cpu", hostname = "fresh-node-01")
expect(!isTRUE(enr2$ok), "spent enr token cannot enroll twice")

j <- job_for(b$data$job_id)
expect_equal(j$state, "CERTIFICATE_ISSUED",
             "enroll success advances job to CERTIFICATE_ISSUED")
expect(grepl(enr$data$agent_id, j$log %||% ""),
         "job log records the agent binding")

# Post-consume progress still lands (the job isn't terminal yet) — the
# install keeps reporting until COMPLETED/FAILED.
for (s in c("SERVICES_CONFIGURED", "SERVICES_STARTED",
            "HEARTBEAT_WAITING", "VERIFYING"))
  cops_agent_bootstrap_progress(tok, b$data$job_id, s)
fin <- cops_agent_bootstrap_progress(tok, b$data$job_id, "COMPLETED",
                                     message = "cops-agent 1.1.0.dev16")
expect(isTRUE(fin$ok), "COMPLETED accepted")
j <- job_for(b$data$job_id)
expect_equal(j$status, "done", "COMPLETED marks job done")
expect_equal(as.numeric(j$progress), 1, "done job at 100%")
expect(nzchar(cops_or_dash(j$finished_at, "")), "finished_at stamped")

# --- Failure path -----------------------------------------------------------
b2 <- cops_agent_install_begin(role = "auto", actor = "tester")
tok2 <- sub('.*/cops-agent\\.sh/(bst-[A-Za-z0-9]+).*', "\\1", b2$data$command)
cops_agent_bootstrap_claim(tok2)
cops_agent_bootstrap_progress(tok2, b2$data$job_id, "PACKAGES_INSTALLING")
cops_agent_bootstrap_progress(tok2, b2$data$job_id, "FAILED",
                              message = "pip install failed",
                              error_code = "PACKAGE_INSTALL")
j2 <- job_for(b2$data$job_id)
expect_equal(j2$status, "failed", "FAILED marks job failed")
expect_equal(j2$error_code, "PACKAGE_INSTALL", "error_code journaled")
expect(grepl("pip install failed", j2$message), "failure message journaled")

# --- Retry: same job lineage, NEW token, old one dead ------------------------
rj <- cops_agent_install_retry(b2$data$job_id, actor = "tester")
expect(isTRUE(rj$ok), "retry succeeds on a failed install job")
expect_equal(rj$data$job_id, b2$data$job_id, "retry keeps the same job")
expect_equal(as.numeric(rj$data$attempt), 2, "attempt counter advances")
tok2b <- sub('.*/cops-agent\\.sh/(bst-[A-Za-z0-9]+).*', "\\1", rj$data$command)
expect(!identical(tok2, tok2b), "retry mints a NEW token")
stale <- cops_agent_bootstrap_claim(tok2)
expect(!isTRUE(stale$ok), "old token cannot claim after retry")
j2 <- job_for(b2$data$job_id)
expect_equal(j2$status, "queued", "retry resets job to waiting")
expect_equal(j2$state, "WAITING_FOR_NODE", "retry stage resets")

# Retry on a non-terminal job is refused.
nr <- cops_agent_install_retry(b$data$job_id, actor = "tester")
expect(!isTRUE(nr$ok) && identical(nr$error$status, "not_terminal"),
       "retry on a completed job is refused")

# --- Expiry -------------------------------------------------------------------
b3 <- cops_agent_install_begin(role = "auto", actor = "tester")
tok3 <- sub('.*/cops-agent\\.sh/(bst-[A-Za-z0-9]+).*', "\\1", b3$data$command)
cops_registry_exec(con,
  "UPDATE bootstrap_tokens SET expires_at = '2000-01-01T00:00:00Z'
   WHERE token_hash = ?", list(cops_registry_sha256(tok3)))
ex <- cops_agent_bootstrap_claim(tok3)
expect(!isTRUE(ex$ok) && identical(ex$error$status, "bootstrap_expired"),
       "expired token cannot claim")

# --- bst redaction in the job journal ---------------------------------------
expect(grepl("REDACTED", cops_job_sanitize("token: bst-abc123def456")),
       "journal sanitizer redacts bst-* material")

cat("agent bootstrap session tests: OK\n")
