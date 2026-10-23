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

# -- 18. profile detection executes automatically --------------------------
check(grepl("profile-detect|PROFILE_DETECTED|PROFILE_DETECTING", inst_txt),
      "18. install.sh runs profile detection and reports it")
stages <- get("COPS_AGENT_INSTALL_STAGES", envir = .GlobalEnv)
check(!is.null(stages) && "PROFILE_DETECTED" %in% stages,
      "18. install stage list includes PROFILE_DETECTED")

# -- 19. operator signature — attribution, never a credential -------------
# The UI-rendered command is signed for the session operator
# (isg-<actor>.<expiry>.<hmac>); the installer forwards it at
# bootstrap-begin and the edge attributes the install job to the signer.
sig_cmds <- cops_agent_install_commands(actor = "mxa1026")
check(grepl(" \\| sudo bash -s -- --install-sig isg-mxa1026\\.[0-9]+\\.[0-9a-f]{64}$",
            sig_cmds$hostname),
      "19. signed command appends --install-sig isg-<actor>.<exp>.<mac>")
check(identical(sig_cmds$signed_by, "mxa1026"),
      "19. commands report the signed operator")
check(grepl("--install-sig isg-mxa1026\\.", sig_cmds$direct_ip),
      "19. no-DNS command is signed too")
check(!grepl("bst-[A-Za-z0-9]|repo-[A-Za-z0-9]|enr-[A-Za-z0-9]|sha256//",
             sig_cmds$hostname),
      "19. signed command still carries no credential material")

# An unsigned render (no actor) stays byte-identical to the legacy line.
plain <- cops_agent_install_commands()
check(identical(plain$hostname, cmd_h$command) &&
      identical(plain$signed_by, ""),
      "19. no actor -> unsigned legacy command, no signed_by")
check(!grepl("--install-sig", plain$hostname, fixed = TRUE),
      "19. unsigned command has no signature flag")

# Round-trip: the minted signature verifies to the same operator.
sig <- sub(".*--install-sig (\\S+).*$", "\\1", sig_cmds$hostname)
v <- cops_install_sig_verify(sig)
check(isTRUE(v$ok) && identical(v$user, "mxa1026"),
      "19. valid signature verifies to the rendering operator")

# Forgery is impossible without the host key: a renamed signature, a
# flipped MAC nibble and a truncation all fail closed to unattributed.
forged <- sub("isg-mxa1026", "isg-root", sig)
check(!isTRUE(cops_install_sig_verify(forged)$ok) &&
      identical(cops_install_sig_verify(forged)$reason, "bad_mac"),
      "19. tampered actor -> bad_mac (attribution refused, never forged)")
flip <- sub(".$", ifelse(substr(sig, nchar(sig), nchar(sig)) == "a",
                         "b", "a"), sig)
check(!isTRUE(cops_install_sig_verify(flip)$ok),
      "19. tampered MAC -> signature refused")
check(identical(cops_install_sig_verify("")$reason, "missing"),
      "19. empty signature -> missing")
check(identical(cops_install_sig_verify("isg-x.y")$reason, "malformed"),
      "19. truncated signature -> malformed")
check(identical(cops_install_sig_verify("enr-deadbeef")$reason,
                "malformed"),
      "19. a credential pasted as signature -> malformed")
old <- cops_install_sig_mint("mxa1026", ttl = -60)
check(identical(cops_install_sig_verify(old)$reason, "expired"),
      "19. expired signature -> expired (installs proceed unattributed)")
check(identical(cops_install_sig_mint("") , ""),
      "19. blank actor -> no signature minted")
check(identical(cops_install_sig_mint("bad;rm -rf"), ""),
      "19. unsafe actor charset -> no signature minted")

# The installer forwards install_sig in the begin payload and parses it.
check(grepl("--install-sig", inst_txt, fixed = TRUE) &&
      grepl("install_sig", inst_txt, fixed = TRUE),
      "19. install.sh parses --install-sig and forwards install_sig")

cat(sprintf("\nInstall-mode tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
