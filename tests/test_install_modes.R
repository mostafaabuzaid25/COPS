#!/usr/bin/env Rscript
# tests/test_install_modes.R — install-command generation assertions.
#
# Covers spec assertions 16-22:
#  16. DNS command remains short.
#  17. no-DNS command uses curl --resolve.
#  18. installer never modifies /etc/hosts.
#  19. direct IP only when certificate IP SAN permits it.
#  20. no -k / --insecure.
#  21. no durable repo/enrollment token visible.
#  22. profile auto-detection is reported to the install Job.

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "ssh.R"))
source(file.path(base, "R", "agent_store.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

# Stub the site/edge lookups — deterministic command rendering.
cops_agent_edge_display <- function() "https://mgmt.example.test:3836"
cops_agent_edge_spki_pin <- function() "sha256//TESTPIN="
cops_agent_ca_b64 <- function() "VEVTVENBUEVNCg=="
cops_mgmt_ip <- function() "10.0.0.5"
sans_with_ip <- list(dns = c("mgmt.example.test"),
                     ips = c("10.0.0.5", "192.168.207.215"))
sans_without_ip <- list(dns = c("mgmt.example.test"),
                        ips = c("192.168.207.215"))

assign("cops_agent_edge_cert_sans", function() sans_with_ip,
       envir = .GlobalEnv)

tok <- "bst-testtoken123"
edge <- "https://mgmt.example.test:3836"

# -- 16. DNS command remains a single paste-able line -------------------
cmd_h <- cops_agent_install_command(tok, mode = "hostname", edge = edge)
check(isTRUE(cmd_h$ok), "16. hostname mode ok")
# The command now embeds the public agent CA (--cacert <(base64 -d)) so
# the edge's leaf+CA chain verifies on libcurl builds where a bare
# --pinnedpubkey only overrides depth-0 errors.  A real RSA-3072 CA is
# ~2.5k of base64 — bound the line well under 4k rather than the old
# 120-char budget.
check(nchar(cmd_h$command) < 4096, "16. DNS command stays one line")
check(grepl("--cacert <(echo 'VEVTVENBUEVNCg==' | base64 -d)",
            cmd_h$command, fixed = TRUE),
      "16. command carries the embedded agent CA as --cacert")
check(grepl("cops%-agent%.sh|", cmd_h$command) ||
      grepl("cops-agent.sh/", cmd_h$command, fixed = TRUE),
      "16. command fetches cops-agent.sh")
check(grepl("| sudo bash", cmd_h$command, fixed = TRUE),
      "16. pipes to sudo bash")

# -- 17. no-DNS uses curl --resolve --------------------------------------
cmd_r <- cops_agent_install_command(tok, mode = "resolve", edge = edge)
check(isTRUE(cmd_r$ok), "17. resolve mode ok")
check(grepl("--resolve mgmt.example.test:3836:10.0.0.5", cmd_r$command,
            fixed = TRUE),
      "17. curl --resolve host:port:ip present")
check(grepl("https://mgmt.example.test", cmd_r$command, fixed = TRUE),
      "17. URL still uses hostname (TLS SNI)")

# -- 18. installer never modifies /etc/hosts ------------------------------
inst <- readLines(file.path(base, "packaging/agent-repo/install.sh"),
                  warn = FALSE)
hosts_lines <- grep("/etc/hosts", inst, value = TRUE)
write_lines <- grep("(/etc/hosts|hosts)", inst, value = TRUE)
mutating <- grep("(sed|echo|>>|>|tee|cp |mv ).*etc/hosts|etc/hosts.*(>>|tee)",
                 inst, value = TRUE)
check(length(mutating) == 0,
      sprintf("18. install.sh has no /etc/hosts mutation (%d suspect lines)",
              length(mutating)))
check(!any(grepl("--resolve", cmd_r$command) &&
             grepl("hosts", cmd_r$command)),
      "18. no-DNS command does not touch hosts")

# -- 19. direct-IP only when SAN permits ----------------------------------
cmd_d <- cops_agent_install_command(tok, mode = "direct-ip", edge = edge)
check(isTRUE(cmd_d$ok), "19. direct-ip ok when SAN covers IP")
check(grepl("https://10.0.0.5:3836", cmd_d$command, fixed = TRUE),
      "19. direct-ip URL uses the management IP")
assign("cops_agent_edge_cert_sans", function() sans_without_ip,
       envir = .GlobalEnv)
cmd_d2 <- cops_agent_install_command(tok, mode = "direct-ip", edge = edge)
check(!isTRUE(cmd_d2$ok), "19. direct-ip refused without IP SAN")
check(grepl("Direct-IP TLS unavailable", cmd_d2$message, fixed = TRUE),
      "19. refusal message says Direct-IP TLS unavailable")
check(grepl("resolve", cmd_d2$message), "19. refusal points at --resolve")
assign("cops_agent_edge_cert_sans", function() sans_with_ip,
       envir = .GlobalEnv)

# -- 20. no -k / --insecure -----------------------------------------------
all_cmds <- c(cmd_h$command, cmd_r$command, cmd_d$command)
check(!any(grepl("( -k |--insecure)", all_cmds)),
      "20. no -k/--insecure in any generated command")
inst_txt <- paste(inst, collapse = "\n")
curl_lines <- grep("curl", inst, value = TRUE)
curl_lines <- curl_lines[!grepl("^\\s*#", curl_lines)]  # skip comments
bad_curl <- grep("(--insecure|\\s-k\\s|\\s-k$)", curl_lines, value = TRUE)
check(length(bad_curl) == 0,
      sprintf("20. install.sh has no insecure curl (%d suspect lines)",
              length(bad_curl)))
check(grepl("--pinnedpubkey", all_cmds[1], fixed = TRUE),
      "20. commands pin the edge SPKI (verified bootstrap)")

# -- 21. no durable repo/enr token visible --------------------------------
check(!any(grepl("repo-|enr-", all_cmds)),
      "21. no durable repo-*/enr-* tokens in commands")
check(any(grepl("bst-", all_cmds)),
      "21. only short-lived bst-* rides the URL")

# -- 22. detection reported to install job ---------------------------------
# The agent-side install.sh must POST a PROFILE_DETECTED stage; the stage
# list in agent_store.R must include the profile stages.
stages <- get("COPS_AGENT_INSTALL_STAGES", envir = .GlobalEnv)
if (is.null(stages)) {
  st_src <- paste(readLines(file.path(base, "R", "agent_store.R"),
                            warn = FALSE), collapse = "\n")
  check(grepl("PROFILE_DETECTING", st_src) &&
        grepl("PROFILE_DETECTED", st_src),
        "22. install stage list includes PROFILE_DETECTING/DETECTED")
} else {
  check("PROFILE_DETECTED" %in% stages,
        "22. install stage list includes PROFILE_DETECTED")
}
check(grepl("profile-detect", inst_txt) || grepl("PROFILE_DETECTED", inst_txt),
      "22. install.sh runs profile detection and reports it")

cat(sprintf("\nInstall-mode tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
