#!/usr/bin/env Rscript

# Bootstrap-session install tests: the node-initiated begin endpoint
# (POST /api/v1/bootstrap/begin -> cops_agent_bootstrap_begin) mints the
# job-scoped bst-* session server-side; the operator command carries no
# credential at all.  Covers begin/claim/progress/consume/retry/expiry +
# the session-token hygiene rules (hashed at rest, single live token per
# job, supersede-on-rebegin).  Real registry + real jobs journal + a real
# test CA — nothing is mocked at the store layer.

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
source(file.path(repo, "R", "profile_registry.R"))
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

# Seed a fixture agent CA + edge cert so edge display/fingerprint helpers
# have real material to work with.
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

# --- The operator command carries NO credential ----------------------------
b <- cops_agent_install_begin(role = "auto", hostname = "fresh-node-01",
                              actor = "tester")
expect(isTRUE(b$ok), "install_begin succeeds")
expect(grepl("inst-[0-9a-f]{12}$", b$data$job_id), "job id has inst-<hex> form")
expect(grepl(paste0("^curl -fsSL http://[^ ]+/cops-agent\\.sh \\| sudo ",
                    "bash -s -- --install-sig isg-tester\\.[0-9]+\\.",
                    "[0-9a-f]{64}$"), b$data$command),
       "registered command is the HTTP bootstrap line signed for the actor")
expect(!grepl("bst-|repo-|enr-|sha256//|--cacert|--pinnedpubkey",
              b$data$command),
       "no token/fingerprint/pin anywhere in the operator command")

j <- job_for(b$data$job_id)
expect(!is.null(j), "install job journaled")
expect_equal(j$type, "agent.install", "job type is agent.install")
expect_equal(j$status, "queued", "job starts queued")
expect_equal(j$state, "WAITING_FOR_NODE", "job starts WAITING_FOR_NODE")
expect(!grepl("bst-", j$command %||% ""),
       "no bootstrap token in the journaled command field")

# --- Begin: the NODE opens the session (no credential in request) ----------
bg <- cops_agent_bootstrap_begin(hostname = "fresh-node-01",
                                 source_ip = "10.0.0.44")
expect(isTRUE(bg$ok), "bootstrap begin succeeds with no credential")
expect_equal(bg$data$job_id, b$data$job_id,
             "begin binds the pre-registered WAITING_FOR_NODE job")
tok <- bg$data$token
expect(grepl("^bst-[0-9a-f]{48}$", tok), "begin mints a bst-* session token")
expect(nzchar(cops_or_dash(bg$data$ca_b64, "")),
       "begin returns the agent CA (public bootstrap material)")
expect(nzchar(cops_or_dash(bg$data$ca_fingerprint, "")),
       "begin returns the CA fingerprint for verification")
expect(nzchar(cops_or_dash(bg$data$mgmt$ip, "")) ||
       nzchar(cops_or_dash(bg$data$mgmt$name, "")),
       "begin returns management endpoint facts")

j <- job_for(b$data$job_id)
expect_equal(j$state, "BOOTSTRAP_STARTED", "begin advances the job stage")

# Token hash stored, raw token never lands in the DB.
hashes <- cops_registry_query(con, "SELECT token_hash FROM bootstrap_tokens")
expect(!tok %in% hashes$token_hash, "raw token is NOT stored")
expect(cops_registry_sha256(tok) %in% hashes$token_hash,
       "sha256(token) IS stored")

# A second begin for the same host retires the first token — one live
# session per job.
bg2 <- cops_agent_bootstrap_begin(hostname = "fresh-node-01",
                                  source_ip = "10.0.0.44")
expect(isTRUE(bg2$ok) && !identical(bg2$data$token, tok),
       "re-begin mints a replacement session")
expect(!isTRUE(cops_agent_bootstrap_claim(tok)$ok),
       "superseded token cannot claim")
tok <- bg2$data$token

# Bad hostnames are refused before anything is minted.
bad_hn <- cops_agent_bootstrap_begin(hostname = "bad host; rm -rf /")
expect(!isTRUE(bad_hn$ok), "begin rejects a hostile hostname")

# --- Claim: scoped creds, job advances --------------------------------------
cl <- cops_agent_bootstrap_claim(tok)
expect(isTRUE(cl$ok), "claim succeeds for a live token")
expect(grepl("^repo-", cl$data$repo_key), "claim returns a repo key")
expect(grepl("^enr-", cl$data$enroll_token), "claim returns an enr token")
expect_equal(cl$data$job_id, b$data$job_id, "claim binds to its job")
expect(cops_repo_key_valid(cl$data$repo_key), "minted repo key is live")

# --- Progress: stage transitions + wrong-job guard ---------------------------
p <- cops_agent_bootstrap_progress(tok, b$data$job_id, "TRUST_VERIFIED",
                                   message = "ca verified",
                                   hostname = "fresh-node-01")
expect(isTRUE(p$ok), "progress accepted for bound job+token")
j <- job_for(b$data$job_id)
expect_equal(j$state, "TRUST_VERIFIED", "job state follows stage")
expect_equal(j$target, "fresh-node-01", "hostname binds as job target")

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
# The private key stays node-side: enrollment carries only the CSR —
# nothing in the registry may contain key material.
reg_pem <- cops_registry_query(con,
  "SELECT agent_id FROM assets WHERE agent_id = ?", list(enr$data$agent_id))
expect(nrow(reg_pem) == 1L, "agent registered from the CSR exchange")

cl2 <- cops_agent_bootstrap_claim(tok)
expect(!isTRUE(cl2$ok) && identical(cl2$error$status, "already_completed"),
       "consumed token cannot claim again")
expect_equal(cl2$data$agent_id, enr$data$agent_id,
             "consumed claim reports the bound agent_id")

enr2 <- cops_agent_enroll(cl$data$enroll_token, csr = csr,
                          profile = "cpu", hostname = "fresh-node-01")
expect(!isTRUE(enr2$ok), "spent enr token cannot enroll twice")

j <- job_for(b$data$job_id)
expect_equal(j$state, "CERTIFICATE_ISSUED",
             "enroll success advances job to CERTIFICATE_ISSUED")

for (s in c("SERVICES_CONFIGURED", "SERVICES_STARTED",
            "HEARTBEAT_WAITING", "VERIFYING"))
  cops_agent_bootstrap_progress(tok, b$data$job_id, s)
fin <- cops_agent_bootstrap_progress(tok, b$data$job_id, "COMPLETED",
                                     message = "cops-agent 1.1.0.dev16")
expect(isTRUE(fin$ok), "COMPLETED accepted")
j <- job_for(b$data$job_id)
expect_equal(j$status, "done", "COMPLETED marks job done")
expect_equal(as.numeric(j$progress), 1, "done job at 100%")

# --- Failure path -----------------------------------------------------------
bg3 <- cops_agent_bootstrap_begin(hostname = "fail-node-01",
                                  source_ip = "10.0.0.45")
expect(isTRUE(bg3$ok), "begin without a pre-registered job creates one")
tok3 <- bg3$data$token
cops_agent_bootstrap_claim(tok3)
cops_agent_bootstrap_progress(tok3, bg3$data$job_id, "PACKAGES_INSTALLING")
cops_agent_bootstrap_progress(tok3, bg3$data$job_id, "FAILED",
                              message = "pip install failed",
                              error_code = "PACKAGE_INSTALL")
j3 <- job_for(bg3$data$job_id)
expect_equal(j3$status, "failed", "FAILED marks job failed")
expect_equal(j3$error_code, "PACKAGE_INSTALL", "error_code journaled")

# --- Retry: same job re-armed; the node's next begin mints the new session --
rj <- cops_agent_install_retry(bg3$data$job_id, actor = "tester")
expect(isTRUE(rj$ok), "retry succeeds on a failed install job")
expect_equal(rj$data$job_id, bg3$data$job_id, "retry keeps the same job")
expect_equal(as.numeric(rj$data$attempt), 2, "attempt counter advances")
expect(grepl("^curl -fsSL http://", rj$data$command),
       "retry returns the same tokenless command — no new credential")
expect(!isTRUE(cops_agent_bootstrap_claim(tok3)$ok),
       "retry retires the previous session token")
j3 <- job_for(bg3$data$job_id)
expect_equal(j3$status, "queued", "retry resets job to waiting")
expect_equal(j3$state, "WAITING_FOR_NODE", "retry stage resets")
# The node re-runs the same command; its begin binds back to this job.
bg4 <- cops_agent_bootstrap_begin(hostname = "fail-node-01",
                                  source_ip = "10.0.0.45")
expect(isTRUE(bg4$ok) && identical(bg4$data$job_id, bg3$data$job_id),
       "post-retry begin re-binds the same job lineage")

# Retry on a non-terminal job is refused.
nr <- cops_agent_install_retry(b$data$job_id, actor = "tester")
expect(!isTRUE(nr$ok) && identical(nr$error$status, "not_terminal"),
       "retry on a completed job is refused")

# --- Expiry -------------------------------------------------------------------
bg5 <- cops_agent_bootstrap_begin(hostname = "exp-node-01",
                                  source_ip = "10.0.0.46")
tok5 <- bg5$data$token
cops_registry_exec(con,
  "UPDATE bootstrap_tokens SET expires_at = '2000-01-01T00:00:00Z'
   WHERE token_hash = ?", list(cops_registry_sha256(tok5)))
ex <- cops_agent_bootstrap_claim(tok5)
expect(!isTRUE(ex$ok) && identical(ex$error$status, "bootstrap_expired"),
       "expired token cannot claim")

# --- bst redaction in the job journal ---------------------------------------
expect(grepl("REDACTED", cops_job_sanitize("token: bst-abc123def456")),
       "journal sanitizer redacts bst-* material")

# --- stale-job sweep ---------------------------------------------------------
# Node-driven install rows carry no worker lease, and legacy journal rows
# can be stuck 'running' with lease_until NULL — the engine lease reaper's
# `lease_until != ''` predicate never matches either class.  The sweep
# seals them honestly; fresh rows and queued non-install rows survive.
jcon <- cops_job_db()
old <- format(Sys.time() - 3 * 3600, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
fresh <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

# stale WAITING_FOR_NODE install job (registered, node never began)
# -> TOKEN_EXPIRED
bw <- cops_agent_install_begin(role = "auto", hostname = "stale-node-01",
                               actor = "tester")
cops_registry_exec(jcon, "UPDATE jobs SET updated_at = ? WHERE job_id = ?",
                   list(old, bw$data$job_id))
# stale mid-stage install row -> INSTALL_TIMEOUT
cops_registry_exec(jcon, paste0(
  "INSERT INTO jobs (job_id, type, status, state, created_at, ",
  "started_at, updated_at) VALUES ('inst-stale-mid', 'agent.install', ",
  "'running', 'PACKAGES_INSTALLING', ?, ?, ?)"), list(old, old, old))
# stale leaseless legacy running row -> STALE_JOB
cops_registry_exec(jcon, paste0(
  "INSERT INTO jobs (job_id, type, status, state, created_at, ",
  "started_at, updated_at) VALUES ('legacy-stale-1', 'agent', ",
  "'running', 'running', ?, ?, ?)"), list(old, old, old))
# fresh running leaseless row must survive
cops_registry_exec(jcon, paste0(
  "INSERT INTO jobs (job_id, type, status, state, created_at, ",
  "started_at, updated_at) VALUES ('legacy-live-1', 'agent', ",
  "'running', 'running', ?, ?, ?)"), list(fresh, fresh, fresh))
# queued non-install row must survive — waiting is honest
cops_registry_exec(jcon, paste0(
  "INSERT INTO jobs (job_id, type, status, state, created_at, ",
  "updated_at) VALUES ('queued-1', 'collection', 'queued', 'queued', ",
  "?, ?)"), list(old, old))

sealed <- cops_stale_jobs_reap(jcon)
expect(sealed >= 3L, "sweep seals stale install + leaseless rows")
j6 <- job_for(bw$data$job_id)
expect_equal(j6$status, "failed", "stale waiting job sealed failed")
expect_equal(j6$error_code, "TOKEN_EXPIRED", "stale waiting = TOKEN_EXPIRED")
mid <- DBI::dbGetQuery(jcon, "SELECT status, error_code FROM jobs
                             WHERE job_id = 'inst-stale-mid'")
expect_equal(mid$status, "failed", "stale mid-stage sealed failed")
expect_equal(mid$error_code, "INSTALL_TIMEOUT", "mid-stage = INSTALL_TIMEOUT")
leg <- DBI::dbGetQuery(jcon, "SELECT status, error_code FROM jobs
                             WHERE job_id = 'legacy-stale-1'")
expect_equal(leg$error_code, "STALE_JOB", "leaseless running = STALE_JOB")
live <- DBI::dbGetQuery(jcon, "SELECT status FROM jobs
                              WHERE job_id = 'legacy-live-1'")
expect_equal(live$status, "running", "fresh running row survives")
q <- DBI::dbGetQuery(jcon, "SELECT status FROM jobs
                           WHERE job_id = 'queued-1'")
expect_equal(q$status, "queued", "queued non-install row survives")
DBI::dbDisconnect(jcon)

# --- Operator signature -> install attribution --------------------------------
# The UI-rendered command carries isg-<actor>.<exp>.<hmac>; install.sh
# forwards it as install_sig at bootstrap-begin.  A verified signature
# stamps the job actor + requested_by and the bootstrap token's
# created_by; a forged/expired/missing one never blocks the install —
# it just lands unattributed ("agent-bootstrap").
sg <- cops_install_sig_mint("mxa1026")
expect(grepl("^isg-mxa1026\\.[0-9]+\\.[0-9a-f]{64}$", sg),
       "mint produces isg-<actor>.<epoch>.<hmac>")

bg6 <- cops_agent_bootstrap_begin(hostname = "signed-node-01",
                                  source_ip = "10.0.0.47",
                                  install_sig = sg)
expect(isTRUE(bg6$ok), "begin with a valid signature succeeds")
expect_equal(bg6$data$installed_by, "mxa1026",
             "verified signature resolves the operator")
j6b <- job_for(bg6$data$job_id)
expect_equal(j6b$actor, "mxa1026",
             "install job actor records the signer, not agent-bootstrap")
expect_equal(j6b$requested_by, "mxa1026",
             "install job requested_by records the signer")
expect(grepl("install signed by mxa1026", j6b$message %||% "",
             fixed = TRUE),
       "job message surfaces the installer attribution")
bt <- cops_registry_query(con,
  "SELECT created_by FROM bootstrap_tokens WHERE job_id = ?",
  list(bg6$data$job_id))
expect_equal(cops_registry_str(bt$created_by[1L]), "mxa1026",
             "bootstrap token created_by records the signer")

# A tampered signature cannot transfer attribution to another user.
bg7 <- cops_agent_bootstrap_begin(
  hostname = "forged-node-01", source_ip = "10.0.0.48",
  install_sig = sub("isg-mxa1026", "isg-root", sg))
expect(isTRUE(bg7$ok), "forged signature never blocks the install")
expect_equal(bg7$data$installed_by, "",
             "forged signature resolves to no operator")
j7 <- job_for(bg7$data$job_id)
expect_equal(j7$actor, "agent-bootstrap",
             "forged signature keeps the unattributed actor")
expect(grepl("signature rejected", j7$log %||% j7$message %||% ""),
       "journal records the rejected signature honestly")

# An expired signature also fails closed to unattributed.
old_sg <- cops_install_sig_mint("mxa1026", ttl = -60)
bg8 <- cops_agent_bootstrap_begin(hostname = "exp-sig-node-01",
                                  source_ip = "10.0.0.49",
                                  install_sig = old_sg)
expect(isTRUE(bg8$ok) && identical(bg8$data$installed_by, ""),
       "expired signature installs unattributed")
j8 <- job_for(bg8$data$job_id)
expect_equal(j8$actor, "agent-bootstrap",
             "expired signature keeps the unattributed actor")

# No signature at all -> the legacy agent-bootstrap attribution path.
bg9 <- cops_agent_bootstrap_begin(hostname = "plain-node-01",
                                  source_ip = "10.0.0.50")
expect(isTRUE(bg9$ok) && identical(bg9$data$installed_by, ""),
       "unsigned install resolves no operator")
expect_equal(job_for(bg9$data$job_id)$actor, "agent-bootstrap",
             "unsigned install keeps agent-bootstrap attribution")

# The signature is the ONLY attribution channel — it never lands in
# the journaled command field or the session token material.
expect(!grepl("isg-", j6b$command %||% ""),
       "job command field never carries the signature blob")
expect(grepl("^bst-", bg6$data$token) &&
       !grepl("isg-", bg6$data$token),
       "session token is bst-* material, not the signature")

cat("agent bootstrap session tests: OK\n")
