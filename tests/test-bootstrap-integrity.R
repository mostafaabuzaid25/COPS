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

for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_match <- function(x, pat, msg)
  if (!grepl(pat, x)) stop(msg, call. = FALSE)
expect_no_match <- function(x, pat, msg)
  if (grepl(pat, x)) stop(msg, call. = FALSE)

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
               "--version", "--upgrade", "--migrate")) {
  expect_match(header, gsub("-", "\\-", flag, fixed = TRUE),
               paste("install.sh header must document", flag))
  expect_match(sh_src, gsub("-", "\\-", flag, fixed = TRUE),
               paste("install.sh parser must accept", flag))
}
# No documented insecure path in the header (the only --insecure text
# allowed is the "no --insecure path" statement itself).
expect_no_match(header, "fsSLk|curl -k|use --insecure|--insecure to",
                "install.sh header must not document an insecure fetch")
# The only --insecure in the file is the fingerprint-verified CA fetch.
ins <- gregexpr("--insecure", sh_src)[[1]]
expect(length(ins) == 3L || length(ins) == 2L,
       "install.sh --insecure occurrences must be the fingerprint-verified fetch + comments only")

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

cat("bootstrap integrity tests: OK\n")
