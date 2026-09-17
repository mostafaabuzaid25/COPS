#!/usr/bin/env Rscript
# tests/test-generic-bmc-console.R — generic BMC console contract.
#
#   * canonical console types are ssh/sol/bmc_web/kvm; deprecated "idrac"
#     and "bmc" map to "bmc_web"; "kvm" is a REAL distinct type and never
#     maps to "bmc_web" (regression guard for the old conflation bug)
#   * the embedded session targets https://<verified-bmc>/ — the operator
#     drives the BMC's own web UI (incl. its virtual console)
#   * --ignore-certificate-errors is emitted ONLY under the explicit
#     bmc_console_insecure_tls site policy — never by default
#   * deprecated start functions remain as thin aliases to the generic
#     implementations (compatibility, not canonical API)
#   * cops_console_start_bmc_kvm requires a provider capability — a bare
#     BMC address never claims KVM
#   * session ids are keyed node+console_type so bmc_web/kvm/sol/ssh
#     coexist for the same asset

`%||%` <- function(x, y) if (is.null(x)) y else x
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

base <- getwd()
root <- tempfile("cops-bmc-console-"); dir.create(root, recursive = TRUE)
token_file <- file.path(root, "tokens")

# --- stubs ------------------------------------------------------------------
cops_site <- function() list(
  console_token_file = token_file,
  console_ttl = 300,
  console_log_dir = file.path(root, "logs"),
  bmc_console_insecure_tls = "",
  fnd = "cops.example.test")
cops_auth_mode <- function() "NORMAL"
cops_is_authorized <- function(actor, capability) identical(actor, "operator")
cops_session_validate <- function(token, touch = FALSE) {
  if (identical(token, "valid-session")) data.frame(username = "operator") else NULL
}
cops_cache_time_machine_active <- function() FALSE
cops_console_cleanup <- function() invisible(NULL)
cops_console_remove_by_node_and_type <- function(node, type) invisible(NULL)
cops_console_kill_processes <- function(token_line) invisible(NULL)
# Verified endpoint + provider stubs — no real BMC, no real X session.
cops_oob_endpoint <- function(node) {
  if (identical(node, "darknode"))
    return(list(ok = FALSE, message = "no verified BMC endpoint"))
  list(ok = TRUE, bmc_ip = "10.0.0.40")
}
.test_env <- new.env()
.test_env$kvm_ok <- TRUE
cops_bmc_kvm_provider <- function(node, ep = NULL, runtime_ok = NULL) {
  if (isTRUE(.test_env$kvm_ok))
    list(supported = TRUE, provider = "generic_web",
         note = "launch virtual console from BMC web UI")
  else
    list(supported = FALSE, provider = "none", reason = "kvm_unsupported",
         note = "no KVM provider declared")
}
source(file.path(base, "R", "zz_console.R"))

# The X session itself is stubbed — defined AFTER the source so it
# overrides the real implementation (no Xvfb/Chromium in the sandbox).
.test_env$last_x_ip <- NULL
cops_console_start_x_session_bmc <- function(session_id, bmc_ip) {
  .test_env$last_x_ip <- bmc_ip
  list(token = paste0(session_id, ": 127.0.0.1:15000"),
       target = "127.0.0.1:15000")
}

# --- type mapping: deprecated aliases -> canonical "bmc_web"; kvm is real --
g <- cops_console_start("node01", "bmc_web", actor = "operator",
                        auth_session = "valid-session")
expect(identical(g$console_type, "bmc_web") && grepl("^bmc_web_", g$session_id),
       "bmc_web console type is canonical")
expect(identical(.test_env$last_x_ip, "10.0.0.40"),
       "the embedded session targets the verified BMC endpoint")

g2 <- cops_console_start("node01", "kvm", actor = "operator",
                         auth_session = "valid-session")
expect(identical(g2$console_type, "kvm") && grepl("^kvm_", g2$session_id),
       "kvm is a distinct canonical type — never aliased to bmc_web")
expect(identical(g2$console_label, "KVM Console"),
       "kvm session carries the KVM Console label")
expect(identical(g$console_label, "BMC Web"),
       "bmc_web session carries the BMC Web label")
g3 <- cops_console_start("node01", "idrac", actor = "operator",
                         auth_session = "valid-session")
expect(identical(g3$console_type, "bmc_web"),
       "deprecated 'idrac' type maps to bmc_web")
g4 <- cops_console_start("node01", "bmc", actor = "operator",
                         auth_session = "valid-session")
expect(identical(g4$console_type, "bmc_web"),
       "deprecated 'bmc' type maps to bmc_web")

# Session coexistence: same node, different console types — distinct session
# ids and no eviction of the bmc_web grant when kvm opens.
expect(!identical(g$session_id, g2$session_id),
       "bmc_web and kvm sessions for one node coexist (node+type keying)")

# --- endpoint resolution failure is honest -----------------------------------
bad <- tryCatch({
  cops_console_start("darknode", "bmc_web", actor = "operator",
                     auth_session = "valid-session")
  FALSE
}, error = function(e) grepl("no verified BMC endpoint", conditionMessage(e),
                             fixed = TRUE))
expect(bad, "a node without a verified BMC endpoint cannot open the console")

# --- KVM requires a provider capability --------------------------------------
.test_env$kvm_ok <- FALSE
bad2 <- tryCatch({
  cops_console_start_bmc_kvm("node01", "sess-x")
  FALSE
}, error = function(e) grepl("KVM console unavailable", conditionMessage(e),
                             fixed = TRUE))
expect(bad2, "KVM console refuses when no provider capability exists")
.test_env$kvm_ok <- TRUE
kv <- cops_console_start_bmc_kvm("node01", "sess-y")
expect(grepl("bmc-kvm:", kv$target, fixed = TRUE),
       "KVM-capable provider opens the BMC-embedded console")

# --- deprecated start functions are thin aliases -----------------------------
src <- paste(readLines(file.path(base, "R", "zz_console.R"), warn = FALSE),
             collapse = "\n")
expect(grepl("cops_console_start_idrac <- function(node, session_id) {\n  cops_console_start_bmc_web(node, session_id)",
             src, fixed = TRUE) ||
       grepl("cops_console_start_idrac.*cops_console_start_bmc_web", src),
       "cops_console_start_idrac is an alias to the generic bmc_web start")
expect(!grepl("idrac.open|kvm.open", src),
       "zz_console carries no Dell-gated capability names")

# --- TLS posture: --ignore-certificate-errors is policy-gated ----------------
code_lines <- grep("^\\s*#", readLines(
  file.path(base, "R", "zz_console.R"), warn = FALSE),
  value = TRUE, invert = TRUE)
code <- paste(code_lines, collapse = "\n")
expect(grepl("bmc_console_insecure_tls|COPS_BMC_CONSOLE_INSECURE_TLS", code),
       "insecure TLS requires an explicit site-policy switch")
# The flag may only appear inside the policy-gated branch.
flag_lines <- code_lines[grepl("ignore-certificate-errors", code_lines,
                               fixed = TRUE)]
expect(length(flag_lines) == 1L &&
         grepl("tls_flags <-", flag_lines, fixed = TRUE),
       "--ignore-certificate-errors is emitted only by the policy-gated flag line")

cat("generic BMC console tests: OK\n")
