#!/usr/bin/env Rscript

# Bootstrap integrity tests — the canonical agent install path.
#
# Asserts the credential-separation and verified-TLS contract:
#   * no supported bootstrap command carries -k / --insecure / 0.0.0.0 /
#     :8001 / cops-agent.sh
#   * repo-* keys CANNOT enroll; enr-* tokens CANNOT unlock the package
#     index — the two credentials are structurally separate
#   * the generated install URL uses the configured canonical edge
#   * install.sh documents exactly the flags its parser accepts and never
#     documents an insecure path
#   * cops_agent_inventory_profile() contains no hostname-pattern
#     inference (naming-convention guessing is retired)

tmp <- tempfile("bootstrap-"); dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "registry.sqlite"),
           COPS_AGENT_CA_DIR = file.path(tmp, "ca"))

# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_match <- function(x, pat, msg)
  if (!any(grepl(pat, x))) stop(msg, call. = FALSE)
expect_no_match <- function(x, pat, msg)
  if (any(grepl(pat, x))) stop(msg, call. = FALSE)

src <- function(path) paste(readLines(path, warn = FALSE), collapse = "\n")

# ---------------------------------------------------------------------------
# 1. No supported bootstrap disables TLS verification or uses legacy routes
# ---------------------------------------------------------------------------
snippet <- cops_agent_bootstrap_lines(
  repo_key = "repo-test", enr_token = "enr-test", role = "cpu")
expect_no_match(snippet, "-k", "bootstrap must not contain curl -k")
expect_no_match(snippet, "--insecure", "bootstrap must not contain --insecure")
expect_no_match(snippet, "0\\.0\\.0\\.0", "bootstrap must not render 0.0.0.0")
expect_no_match(snippet, ":8001", "bootstrap must not use the retired :8001")
expect_no_match(snippet, "cops-agent\\.sh",
                "bootstrap must not reference retired cops-agent.sh")
expect_match(snippet, "install\\.sh", "bootstrap uses install.sh")
expect_match(snippet, "--cacert", "bootstrap uses verified --cacert TLS")
expect_match(snippet, ":3836", "bootstrap uses the canonical agent edge")

# Hardened edge default (COPS_AGENT_EDGE_ALLOW_HTTP unset/0): no
# plaintext http:// bootstrap may be advertised — the default edge 403s it.
Sys.unsetenv("COPS_AGENT_EDGE_ALLOW_HTTP")
expect_no_match(snippet, "http://.*:3836",
                "hardened edge must not advertise plaintext bootstrap")
expect_match(snippet, "trusted CA|out-of-band",
             "fresh-node path must state a trusted CA is required")

# With the migration switch explicitly on, the fingerprint-pinned public
# bootstrap may be shown — clearly labeled, fingerprint mandatory.
Sys.setenv(COPS_AGENT_EDGE_ALLOW_HTTP = "1")
snip_http <- cops_agent_bootstrap_lines(
  repo_key = "repo-test", enr_token = "enr-test", role = "cpu")
expect_match(snip_http, "http://.*:3836/api/v1/agents/ca",
             "ALLOW_HTTP=1 edge may advertise the public CA fetch")
expect_match(snip_http, "ingerprint",
             "public bootstrap must be labeled fingerprint-pinned")
expect_no_match(snip_http, "-k|--insecure",
                "public bootstrap still carries no insecure flag")
Sys.unsetenv("COPS_AGENT_EDGE_ALLOW_HTTP")

# The service-layer generators produce the same canonical commands.
svc_src <- src("R/services/agent_service.R")
expect_no_match(svc_src, ":8001", "service must not generate :8001 URLs")
expect_no_match(svc_src, "cops-agent\\.sh",
                "service must not reference cops-agent.sh")
expect_no_match(svc_src, "fsSLk", "service bootstrap must not use -k")

# Every UI-generated command surface is canonical too.
ui_src <- src("R/agent_ui.R")
expect_no_match(ui_src, "fsSLk", "Agent Management must not emit -k")
expect_no_match(ui_src, "0\\.0\\.0\\.0:3836",
                "Agent Management must not emit 0.0.0.0")

# ---------------------------------------------------------------------------
# 2. Credential separation is structural, not cosmetic
# ---------------------------------------------------------------------------
# A repo key is never an enrollment credential.
con <- cops_registry_db(); cops_registry_init(con)
k <- cops_repo_key_create(note = "test", created_by = "test")
res <- cops_agent_enroll(k$key, csr = "dummy-csr", profile = "cpu",
                         hostname = "h", fqdn = "h.example")
expect(!isTRUE(res$ok), "repo key must NOT enroll (authorization refused)")

# An enrollment token is never a package-index credential.
tok <- cops_agent_enroll_token_create(profile = "cpu", created_by = "test")
expect(!cops_repo_key_valid(tok$token),
       "enrollment token must NOT unlock the package index")

# The edge repo-key check only queries the repo_keys table — an enr-*
# token can never satisfy index auth.
api_src <- src("bin/cops-api")
expect_match(api_src, "repo key unlocks the.*pip index ONLY",
             "edge documents repo-key scope")
rk_start <- regexpr("def _repo_key_ok", api_src, fixed = TRUE)
rk_next <- regexpr("\ndef ", substring(api_src, rk_start + 1L),
                   fixed = TRUE)
rk_body <- substr(api_src, rk_start, rk_start + rk_next)
expect(nchar(rk_body) > 50L, "could not isolate _repo_key_ok body")
expect_match(rk_body, "repo_keys", "index auth must check repo_keys")
expect_no_match(rk_body, "enrollment_tokens",
                "index auth must not consult enrollment tokens")

# ---------------------------------------------------------------------------
# 3. Agent Management never claims the repo key enrolls
# ---------------------------------------------------------------------------
expect_no_match(ui_src, "same key unlocks the repo.*enroll",
                "UI must not claim the repo key enrolls")
expect_match(ui_src, "package download access only",
             "repo-key card states package-only scope")

# ---------------------------------------------------------------------------
# 4. install.sh — help text matches the actual parser, no insecure docs
# ---------------------------------------------------------------------------
sh_src <- src("packaging/agent-repo/install.sh")
header <- paste(grep("^#", strsplit(sh_src, "\n")[[1]], value = TRUE),
                collapse = "\n")
for (flag in c("--server", "--key", "--enroll-token", "--ca", "--ca-fp",
               "--version", "--upgrade", "--migrate", "--bootstrap")) {
  expect_match(header, gsub("-", "\\-", flag, fixed = TRUE),
               paste("install.sh header must document", flag))
  expect_match(sh_src, gsub("-", "\\-", flag, fixed = TRUE),
               paste("install.sh parser must accept", flag))
}
# No documented insecure path in the header (the only --insecure text
# allowed is the "no --insecure path" statement itself).
expect_no_match(header, "fsSLk|curl -k|use --insecure|--insecure to",
                "install.sh header must not document an insecure fetch")
# There is NO insecure fetch at all: the served script carries the agent
# CA (fingerprint-verified before trust), and the fallback CA fetch rides
# the edge peer's --pinnedpubkey (SPKI) or the allowlisted plaintext lane
# with the same fingerprint check afterwards.  Every --insecure mention
# must be a comment documenting that absence — never an executable curl.
sh_lines <- strsplit(sh_src, "\n")[[1]]
ins_lines <- grep("--insecure", sh_lines, value = TRUE)
non_comment_ins <- ins_lines[!grepl("^\\s*#", ins_lines)]
fetch_lines <- grep("curl", non_comment_ins, value = TRUE)
expect(length(fetch_lines) == 0L,
       "no --insecure curl fetch may exist — the edge is SPKI-pinned")
# The public CA fetch must be verified (pinnedpubkey or --cacert) and
# carry NO credentials (key/token are never sent before trust succeeds).
ca_lines <- grep("/api/v1/agents/ca", sh_lines, value = TRUE)
ca_fetch <- grep("curl", ca_lines[!grepl("^\\s*#", ca_lines)], value = TRUE)
if (length(ca_fetch)) {
  expect_no_match(ca_fetch, "--insecure|-k\\b",
                  "the public CA fetch must be verified, never insecure")
}
# The fingerprint check must precede any use of the downloaded CA.
fp_pos <- regexpr("_GOT_FP.*!=.*_WANT_FP|fingerprint", sh_src)
pip_pos <- regexpr("PIP_INDEX_URL", sh_src)
expect(fp_pos > 0 && pip_pos > fp_pos,
       "fingerprint verification must precede credential use")

# ---------------------------------------------------------------------------
# 4b. Fresh-node correctness — no migration-era assumptions
# ---------------------------------------------------------------------------
sh_lines <- strsplit(sh_src, "\n")[[1]]
# --version must make the "already installed" early-exit version-aware:
# a different request on an enrolled node is an upgrade, never a silent
# exit-0 (the dev15/dev16 false-success class).
skip_pos <- grep("already installed and active", sh_lines)[1L]
pin_pos <- grep("!= requested.*upgrading in place", sh_lines)[1L]
expect(!is.na(skip_pos) && !is.na(pin_pos) && pin_pos > skip_pos,
       "--version on an installed node must compare before skipping")
# CA trust is established BEFORE the repo key is persisted — a failed
# bootstrap leaves no credential material on a clean node.
ca_block <- grep("no trusted agent CA on this node", sh_lines)[1L]
key_write <- grep("cops-agent/repo\\.key", sh_lines)
key_write <- key_write[grepl("printf", sh_lines[key_write])][1L]
expect(!is.na(ca_block) && !is.na(key_write) && key_write > ca_block,
       "repo.key must be persisted only after CA trust is established")
# Installed version must be proven through the RUNNING services' own
# APIs, not merely pip show — both agent (:3835) and updater (:3837).
expect_match(sh_src, "_probe_ver 3835 /api/v1/agent/version",
             "agent running version must be probed via its own API")
expect_match(sh_src, "_probe_ver 3837 /api/version",
             "updater running version must be probed via its own API")
expect_match(sh_src, "running cops-agent.*!= installed",
             "running/installed mismatch must fail the install")
# The snippet separates FRESH NODE (primary) from MIGRATION (legacy) and
# never shows --migrate inside the fresh-node command.
fresh_pos <- regexpr("FRESH NODE", snippet)
mig_pos <- regexpr("MIGRATION", snippet)
expect(fresh_pos > 0 && mig_pos > fresh_pos,
       "snippet must lead with FRESH NODE, migration secondary")
fresh_cmd <- regmatches(snippet, regexpr(
  "curl --cacert /tmp[^\n]*", snippet))
expect_no_match(fresh_cmd, "--migrate",
                "fresh-node command must not carry --migrate")

# ---------------------------------------------------------------------------
# 5. No hostname-pattern profile inference anywhere
# ---------------------------------------------------------------------------
inv_body <- paste(deparse(cops_agent_inventory_profile), collapse = "\n")
expect_no_match(inv_body, "grepl",
                "cops_agent_inventory_profile must not regex hostnames")

# ---------------------------------------------------------------------------
# 6. Generated install URL uses the configured canonical edge
# ---------------------------------------------------------------------------
Sys.setenv(COPS_MGMT_EDGE = "https://edge-canonical.example.test:3836")
snip2 <- cops_agent_bootstrap_lines()
expect_match(snip2, "edge-canonical\\.example\\.test",
             "bootstrap must use the configured management edge")
expect_no_match(snip2, "0\\.0\\.0\\.0",
                "bootstrap must never render 0.0.0.0")
Sys.unsetenv("COPS_MGMT_EDGE")

# ---------------------------------------------------------------------------
# 7. One-command install — the credential-free HTTP bootstrap contract.
#    The operator command is `curl -fsSL http://<edge>/cops-agent.sh` —
#    no bst-*/repo-*/enr-*/CA material; the installer opens its own
#    bootstrap-begin session and switches to HTTPS/mTLS after enroll.
# ---------------------------------------------------------------------------
Sys.setenv(COPS_MGMT_EDGE = "https://edge-one.example.test:3836")
one <- cops_agent_install_command()
expect(isTRUE(one$ok), "one-command renders")
one_cmd <- one$command
expect_match(one_cmd, "edge-one\\.example\\.test:3836",
             "one-command uses the configured edge")
# One line fits DNS and no-DNS nodes: the name is fetched first and the
# management IP is the in-pipe fallback — `||` inside a braced group so a
# failed first fetch can never hand bash an empty script.
expect_match(one_cmd,
    "^\\{ curl -fsSL http://edge-one\\.example\\.test:3836/cops-agent\\.sh \\|\\| curl -fsSL http://[0-9.]+:3836/cops-agent\\.sh; \\} \\| sudo bash",
             "one-command is the merged name-or-IP bootstrap line")
expect_match(one_cmd, "\\| sudo bash",
             "one-command pipes to sudo bash")
expect_no_match(one_cmd, "bst-|repo-|enr-|sha256//|--cacert|--pinnedpubkey|--ca-fp",
                "no credential or TLS material anywhere in the command")
expect_no_match(one_cmd, "-k\\b|--insecure",
                "no curl -k/--insecure anywhere in the one-command")
expect_no_match(one_cmd, "0\\.0\\.0\\.0|:8001|--migrate",
                "no wildcard bind, retired port, or migration in the one-command")
expect_no_match(one_cmd, "/etc/hosts",
                "the one-command never touches /etc/hosts")
Sys.unsetenv("COPS_MGMT_EDGE")

cat("bootstrap integrity tests: OK\n")
