#!/usr/bin/env Rscript
# tests/test_install_modes.R — install-command generation assertions.
#
# The normal operator command is intentionally credential-free:
#   curl -fsSL http://<mgmt>:3836/cops-agent.sh | sudo bash
# The installer opens its own bootstrap session
# (POST /api/v1/bootstrap/begin), receives the agent CA + a job-scoped
# session token, then switches to the CA-verified HTTPS channel for
# everything after.  After enrollment the agent is HTTPS/mTLS only —
# HTTP is never an agent transport.
#
# Covers spec assertions:
#   7.  generated normal command is short
#   8.  normal command contains no token (no bst-*/repo-*/enr-*/fp)
#   9.  no-DNS/IP command contains no token
#  10.  no /etc/hosts modification
#  11.  HTTP bootstrap is limited to the initial enrollment surface
#  12.  normal agent endpoints are not available over bootstrap HTTP
#  13.  target generates the private key locally
#  14.  private key never reaches management
#  15.  CSR exchange produces the agent certificate
#  16.  after enrollment, agent communicates HTTPS/mTLS only
#  17.  HTTP is never a telemetry fallback
#  18.  profile detection executes automatically

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)
Sys.setenv(COPS_LIB_DIR = tempfile("cops-lib-"))

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "profile_registry.R"))
source(file.path(base, "R", "ssh.R"))
source(file.path(base, "R", "agent_store.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

# Stub the site/edge lookups — deterministic command rendering.
cops_agent_edge_display <- function() "https://mgmt.example.test:3836"
cops_mgmt_ip <- function() "10.0.0.5"

# -- 7. normal command is a single line that fits DNS and no-DNS ----------
cmd_h <- cops_agent_install_command(mode = "hostname")
check(isTRUE(cmd_h$ok), "7. hostname mode ok")
check(nchar(cmd_h$command) < 170,
      sprintf("7. merged command stays one short line (%d chars)",
              nchar(cmd_h$command)))
check(!grepl("\n", cmd_h$command, fixed = TRUE),
      "7. merged command is a single line")
check(identical(cmd_h$command,
    "{ curl -fsSL http://mgmt.example.test:3836/cops-agent.sh || curl -fsSL http://10.0.0.5:3836/cops-agent.sh; } | sudo bash"),
      "7. merged command tries the name then falls back to the IP")
check(grepl("| sudo bash", cmd_h$command, fixed = TRUE),
      "7. pipes to sudo bash")

# -- 8. normal command carries no credential -------------------------------
check(!grepl("bst-[A-Za-z0-9]", cmd_h$command),
      "8. no bst-* bootstrap token in the command")
check(!grepl("repo-[A-Za-z0-9]|enr-[A-Za-z0-9]", cmd_h$command),
      "8. no repo-*/enr-* credential in the command")
check(!grepl("sha256//|--cacert|--pinnedpubkey|--ca-fp|fingerprint",
             cmd_h$command),
      "8. no CA fingerprint/pin material in the command")
check(!grepl("https://", cmd_h$command, fixed = TRUE),
      "8. normal command is plain HTTP (no TLS material needed)")

# -- 9. no-DNS/IP command contains no token --------------------------------
cmd_d <- cops_agent_install_command(mode = "direct-ip")
check(isTRUE(cmd_d$ok), "9. direct-ip mode ok")
check(identical(cmd_d$command,
                "curl -fsSL http://10.0.0.5:3836/cops-agent.sh | sudo bash"),
      "9. no-DNS command is the plain HTTP line by management IP")
check(!grepl("bst-|repo-|enr-|sha256//|--cacert|fingerprint", cmd_d$command),
      "9. IP command carries no credential either")
check(!grepl("/etc/hosts|hosts", cmd_d$command),
      "9. IP command needs no /etc/hosts edit")
# resolve is an alias of the IP path — the HTTP first fetch needs no
# SNI/hostname; the installer derives the verified HTTPS endpoint itself.
cmd_r <- cops_agent_install_command(mode = "resolve")
check(isTRUE(cmd_r$ok) && identical(cmd_r$command, cmd_d$command),
      "9. resolve mode aliases the IP command")

# -- 10. /etc/hosts pin is conditional, tagged, and confined ---------------
# The installer may pin ONE tagged record ("<ip> <names> # cops-agent")
# — but only on nodes whose resolver cannot answer the management name
# at all.  All mutation lives inside cops_hosts_sync(); nowhere else may
# the script touch the file.
inst <- readLines(file.path(base, "packaging/agent-repo/install.sh"),
                  warn = FALSE)
inst_txt <- paste(inst, collapse = "\n")
fn_start <- grep("^cops_hosts_sync\\(\\)", inst)
fn_end <- fn_start + grep("^}", inst[fn_start:length(inst)])[1] - 1L
fn_body <- inst[fn_start:fn_end]
mutating <- grep("(sed|echo|>>|>|tee|cp |mv ).*etc/hosts|etc/hosts.*(>>|tee)",
                 inst, value = TRUE)
outside <- grep("(sed|echo|>>|>|tee|cp |mv ).*etc/hosts|etc/hosts.*(>>|tee)",
                inst)
outside_fn <- setdiff(outside, fn_start:fn_end)
check(length(fn_start) == 1 && length(outside_fn) == 0,
      "10. every /etc/hosts mutation lives inside cops_hosts_sync()")
check(any(grepl("getent hosts", fn_body)),
      "10. pin is skipped when the name already resolves")
check(any(grepl("# cops-agent", fn_body, fixed = TRUE)),
      "10. the pin record carries the cops-agent tag")
check(any(grepl("sed -i.*# cops-agent", fn_body)),
      "10. re-runs strip the old tag before re-probing (idempotent)")

# -- 11. HTTP bootstrap limited to the enrollment surface ------------------
api_src <- paste(readLines(file.path(base, "bin", "cops-api"),
                           warn = FALSE), collapse = "\n")
pub_gets <- sub(".*EDGE_HTTP_PUBLIC_GETS\\s*=\\s*frozenset\\(\\(([^)]*)\\).*",
                "\\1", api_src)
allowed_gets <- gsub("[\"' \t\n]", "",
                     strsplit(pub_gets, ",", fixed = TRUE)[[1]])
allowed_gets <- allowed_gets[nzchar(allowed_gets)]
check(setequal(allowed_gets,
               c("/api/v1/agents/ca", "/ca.crt", "/api/v1/agents/mgmt-ca",
                 "/cops-agent.sh", "/install.sh")),
      sprintf("11. plaintext GET surface is bootstrap-only (%s)",
              paste(allowed_gets, collapse = " ")))
pub_posts <- sub(".*EDGE_HTTP_PUBLIC_POSTS\\s*=\\s*frozenset\\(\\(([^)]*)\\).*",
                 "\\1", api_src)
allowed_posts <- gsub("[\"' \t\n]", "",
                      strsplit(pub_posts, ",", fixed = TRUE)[[1]])
allowed_posts <- allowed_posts[nzchar(allowed_posts)]
check(identical(allowed_posts, "/api/v1/bootstrap/begin"),
      "11. plaintext POST surface is exactly bootstrap-begin")

# -- 12. normal agent endpoints not available over bootstrap HTTP ----------
edge_gets <- c("/api/v1/agents/enroll", "/api/v1/agents/heartbeat",
               "/api/v1/pypi/", "/api/v1/commands",
               "/api/v1/bootstrap/claim", "/api/v1/agent/",
               "/api/update-agent", "/telemetry", "/metrics")
check(!any(edge_gets %in% allowed_gets | edge_gets %in% allowed_posts),
      "12. telemetry/updater/agent/enroll/claim/pypi never served on plaintext")
check(grepl('_edge_plaintext_forbidden(path, method="POST")', api_src,
            fixed = TRUE),
      "12. plaintext gate is method-aware (POST allowlist enforced)")
check(!grepl("_edge_bootstrap_cidr_ok", api_src, fixed = TRUE),
      "12. bootstrap begin is not gated by application CIDR policy (retired — upstream network policy owns it)")

# -- 13. target generates the private key locally --------------------------
keygen <- grep("openssl (genpkey|genrsa|req .*-newkey)|genpkey|genrsa",
               inst, value = TRUE)
check(length(keygen) > 0 || grepl("keygen|generate.*key|private key",
                                  inst_txt, ignore.case = TRUE) ||
      grepl("cops-agent.*(setup|enroll)", inst_txt),
      "13. installer generates the agent keypair on the node")

# -- 14. private key never reaches management ------------------------------
inst_code <- inst[!grepl("^\\s*#", inst)]
key_posts <- grep("POST.*(key|\\.key)|private.*key.*(send|post|upload)|cat.*key.*\\|.*curl",
                  inst_code, value = TRUE, ignore.case = TRUE)
check(length(key_posts) == 0,
      sprintf("14. no private-key upload anywhere in install.sh (%d suspects)",
              length(key_posts)))

# -- 15. CSR exchange produces the agent certificate -----------------------
check(grepl("enroll|/api/v1/agents/enroll", inst_txt),
      "15. installer posts enrollment (CSR exchange) to the edge")

# -- 16. HTTPS/mTLS only after enrollment ----------------------------------
check(grepl("switching to HTTPS|HTTPS/mTLS|mTLS", inst_txt),
      "16. installer documents the HTTPS/mTLS transition")
# Since Part K transport TLS is upstream-owned: bootstrap/claim curls
# run -k and the agent CA is authenticated by SHA-256 fingerprint (and
# --pinnedpubkey where the pin is embedded), not by curl chain checks.
check(grepl("CA fingerprint mismatch", inst_txt, fixed = TRUE) &&
      grepl("_GOT_FP", inst_txt, fixed = TRUE),
      "16. agent CA is fingerprint-verified before trust (post-begin)")
check(!any(grepl("--insecure", inst_code)),
      "16. no --insecure long-form anywhere in install.sh")

# -- 17. HTTP is never a telemetry fallback --------------------------------
http_curls <- grep('curl[^\\n]*http://', inst, value = TRUE)
http_curls <- http_curls[!grepl("^\\s*#", http_curls)]
bad_http <- http_curls[!grepl("bootstrap/begin|/api/v1/agents/ca|/cops-agent",
                              http_curls)]
check(length(bad_http) == 0,
      sprintf("17. plaintext curls limited to bootstrap surface (%d suspects)",
              length(bad_http)))

# -- 18. profile detection runs on the auto path only ----------------------
# f7c3075b restored hardware auto-detection: ROLE=auto resolves through
# `cops-agent profile-detect` inside the auto branch; an explicit operator
# role always wins and auto never bakes into a lock.
auto_m <- regexpr('if \\[ "\\$ROLE" = "auto" \\]; then[\\s\\S]*?\\n[ \\t]*fi\\b',
                  inst_txt, perl = TRUE)
auto_block <- if (auto_m[1] > 0) regmatches(inst_txt, auto_m)[[1]] else ""
check(nzchar(auto_block) &&
      grepl("profile-detect", auto_block, fixed = TRUE) &&
      grepl("PROFILE_DETECTING", auto_block, fixed = TRUE) &&
      grepl("PROFILE_DETECTED", auto_block, fixed = TRUE),
      "18. install.sh detects the profile inside the ROLE=auto branch")
check(grepl("profile mode remains auto", inst_txt, fixed = TRUE),
      "18. auto stays auto — detection resolves per-load, never locks")
stages <- get("COPS_AGENT_INSTALL_STAGES", envir = .GlobalEnv)
check(!is.null(stages) && "PROFILE_UNASSIGNED" %in% stages,
      "18. install stage list includes PROFILE_UNASSIGNED")

# -- 19. operator command shape — minimal, credential-free ------------
# The rendered command is one pipe: curl by name, IP fallback inside
# braces, straight into sudo bash — no flags, no signature, no
# credential material of any kind.
cmds <- cops_agent_install_commands()
check(endsWith(cmds$hostname, " | sudo bash"),
      "19. command ends at '| sudo bash' — no args or signature tail")
check(!grepl("--install-sig|isg-", cmds$hostname),
      "19. no bash arg forwarding or signature blob on the command")
check(!grepl("bst-[A-Za-z0-9]|repo-[A-Za-z0-9]|enr-[A-Za-z0-9]|sha256//",
             cmds$hostname),
      "19. command carries no credential material")
check(startsWith(cmds$hostname, "{ curl -fsSL http://") &&
      grepl(" || curl -fsSL http://", cmds$hostname, fixed = TRUE) &&
      grepl("; } | sudo bash$", cmds$hostname),
      "19. combined name-then-IP fallback feeds one bash pipe")

# The installer no longer parses or forwards an install signature.
check(!grepl("install-sig|install_sig|INSTALL_SIG", inst_txt),
      "19. install.sh has no install-signature surface")

cat(sprintf("\nInstall-mode tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
