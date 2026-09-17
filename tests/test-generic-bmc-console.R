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
#   * cops_console_start_bmc_kvm dispatches through BmcKvmProvider.start —
#     NEVER the BMC Web X-session launcher; a provider without an
#     executable launcher is unsupported (generic_web is not a KVM
#     provider — OPEN BMC already provides that workflow)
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
.test_env$kvm_start_calls <- 0L
.test_env$x_start_calls <- 0L
# The provider descriptor is the real contract shape: supported providers
# carry an executable launcher; a BMC-web-only workflow is NOT a KVM
# provider (generic_web → supported = FALSE, kvm_provider_not_implemented).
cops_bmc_kvm_provider <- function(node, ep = NULL, runtime_ok = NULL) {
  if (isTRUE(.test_env$kvm_ok))
    list(supported = TRUE, provider = "dell_idrac",
         mode = "html5_vconsole", launcher = "embedded_browser",
         console_path = "/console", reason = "",
         note = "Dell iDRAC9 HTML5 Virtual Console")
  else
    list(supported = FALSE, provider = "generic_web",
         mode = "unimplemented", launcher = NULL,
         reason = "kvm_provider_not_implemented",
         note = "the BMC web UI is the bmc_web console — not a KVM provider")
}
source(file.path(base, "R", "zz_console.R"))

# BmcKvmProvider.start — the ONLY path a KVM session may take.  The stub
# mirrors the real contract (oob_service.R) and records every invocation.
cops_bmc_kvm_provider_start <- function(prov, node, ep, session_id) {
  .test_env$kvm_start_calls <- .test_env$kvm_start_calls + 1L
  if (is.null(prov) || !isTRUE(prov$supported) || is.null(prov$launcher))
    stop(paste("KVM console unavailable:",
               cops_or_dash(prov$note, "no KVM provider for this asset")))
  list(token = paste0(session_id, ": 127.0.0.1:15001"),
       target = paste0("bmc-kvm:", ep$bmc_ip),
       provider = prov$provider)
}

# The X session itself is stubbed — defined AFTER the source so it
# overrides the real implementation (no Xvfb/Chromium in the sandbox).
.test_env$last_x_ip <- NULL
cops_console_start_x_session_bmc <- function(session_id, bmc_ip) {
  .test_env$x_start_calls <- .test_env$x_start_calls + 1L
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
# Backend dispatch proof: OPEN BMC used the BMC Web X launcher and must
# never touch BmcKvmProvider.start.
expect(identical(.test_env$x_start_calls, 1L) &&
       identical(.test_env$kvm_start_calls, 0L),
       "OPEN BMC invokes the BMC Web launcher, never the KVM provider start")

g2 <- cops_console_start("node01", "kvm", actor = "operator",
                         auth_session = "valid-session")
expect(identical(g2$console_type, "kvm") && grepl("^kvm_", g2$session_id),
       "kvm is a distinct canonical type — never aliased to bmc_web")
# Backend dispatch proof: KVM went through BmcKvmProvider.start and must
# never touch the generic BMC Web launcher.
expect(identical(.test_env$kvm_start_calls, 1L) &&
       identical(.test_env$x_start_calls, 1L),
       "KVM CONSOLE invokes the KVM provider start, never the BMC Web launcher")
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

# --- KVM requires a provider with an executable launcher --------------------
# A BMC-web-only workflow is generic_web → supported = FALSE with
# kvm_provider_not_implemented; OPEN BMC already owns that workflow.
.test_env$kvm_ok <- FALSE
x_before <- .test_env$x_start_calls
bad2 <- tryCatch({
  cops_console_start_bmc_kvm("node01", "sess-x")
  FALSE
}, error = function(e) grepl("KVM console unavailable", conditionMessage(e),
                             fixed = TRUE))
expect(bad2, "KVM console refuses when the provider has no real launcher")
expect(identical(.test_env$x_start_calls, x_before),
       "an unsupported KVM provider never reaches the BMC Web launcher")
.test_env$kvm_ok <- TRUE
kv <- cops_console_start_bmc_kvm("node01", "sess-y")
expect(grepl("bmc-kvm:", kv$target, fixed = TRUE) &&
       identical(kv$provider, "dell_idrac"),
       "KVM session starts through the vendor provider contract")
expect(identical(.test_env$x_start_calls, x_before),
       "a supported KVM start never reaches the BMC Web launcher")

# Static guard: the KVM start path never calls the BMC Web launcher —
# this is the regression check for the shared-payload bug.  Extract the
# whole function body (def line to the next top-level function).
kvm_lines <- readLines(file.path(base, "R", "zz_console.R"), warn = FALSE)
fn_start <- grep("^cops_console_start_bmc_kvm <- function", kvm_lines)[1L]
fn_end <- grep("^[a-zA-Z_.]+ <- function", kvm_lines)
fn_end <- min(fn_end[fn_end > fn_start]) - 1L
kvm_fn <- paste(grep("^\\s*#", kvm_lines[fn_start:fn_end],
                     value = TRUE, invert = TRUE), collapse = "\n")
expect(grepl("cops_bmc_kvm_provider_start", kvm_fn, fixed = TRUE),
       "KVM start dispatches through BmcKvmProvider.start")
expect(!grepl("x_session_bmc|start_bmc_web", kvm_fn),
       "cops_console_start_bmc_kvm never invokes the BMC Web launcher")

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
