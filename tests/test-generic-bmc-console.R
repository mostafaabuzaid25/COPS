#!/usr/bin/env Rscript
# tests/test-generic-bmc-console.R — generic BMC console contract.
#
#   * canonical console types are ssh/sol/bmc_web/vnc; deprecated "idrac"
#     and "bmc" map to "bmc_web"; "kvm" is a deprecated alias that maps to
#     "vnc" and never maps to "bmc_web" (regression guard for the old
#     conflation bug)
#   * the embedded bmc_web session targets https://<verified-bmc>/ — the
#     operator drives the BMC's own web UI (incl. its virtual console)
#   * VNC is a REAL native-client session: cops_console_start_vnc resolves
#     the credential profile's vnc block and launches
#     cops_console_start_x_session_vnc — NEVER the BMC Web (Chromium)
#     launcher; the VNC secret travels only to the server-side launcher
#   * --ignore-certificate-errors is emitted ONLY under the explicit
#     bmc_console_insecure_tls site policy — never by default
#   * deprecated start functions remain as thin aliases to the generic
#     implementations (compatibility, not canonical API)
#   * session ids are keyed node+console_type so bmc_web/vnc/sol/ssh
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
  vnc_default_port = 5901L,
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
# Verified endpoint + VNC credential stubs — no real BMC, no real X session.
cops_oob_endpoint <- function(node) {
  if (identical(node, "darknode"))
    return(list(ok = FALSE, message = "no verified BMC endpoint"))
  list(ok = TRUE, bmc_ip = "10.0.0.40")
}
.test_env <- new.env()
.test_env$vnc_ok <- TRUE
.test_env$vnc_start_calls <- 0L
.test_env$x_start_calls <- 0L
# VNC availability descriptor + credential lookup — the real contract shape
# from oob_service.R (cops_oob_vnc_config / cops_oob_vnc_lookup).
cops_oob_vnc_config <- function(node, ep = NULL, runtime_ok = NULL,
                                client_ok = NULL) {
  if (isTRUE(.test_env$vnc_ok))
    list(available = TRUE, provider = "vnc", enabled = TRUE,
         port = 5901L, password_configured = TRUE,
         endpoint = "10.0.0.40:5901", reason = "",
         note = "Real VNC console through the native VNC client")
  else
    list(available = FALSE, provider = "vnc", enabled = FALSE,
         port = NULL, password_configured = FALSE, endpoint = "",
         reason = "vnc_not_configured",
         note = "no VNC configuration on the bound credential profile")
}
cops_oob_vnc_lookup <- function(node, creds_path = NULL) {
  if (isTRUE(.test_env$vnc_ok))
    list(ok = TRUE, enabled = TRUE, port = 5901L,
         password = "vnc-secret-resolved", password_configured = TRUE,
         profile = "p1")
  else
    list(ok = FALSE, error_code = "vnc_not_configured",
         message = "no VNC configuration", password = "")
}
source(file.path(base, "R", "zz_console.R"))

# The X sessions themselves are stubbed — defined AFTER the source so they
# override the real implementations (no Xvfb/Chromium/vncviewer here).  The
# two launchers MUST be different functions — the regression guard for the
# shared-payload bug.
.test_env$last_x_ip <- NULL
cops_console_start_x_session_bmc <- function(session_id, bmc_ip) {
  .test_env$x_start_calls <- .test_env$x_start_calls + 1L
  .test_env$last_x_ip <- bmc_ip
  list(token = paste0(session_id, ": 127.0.0.1:15000"),
       target = "127.0.0.1:15000")
}
.test_env$last_vnc <- NULL
cops_console_start_x_session_vnc <- function(session_id, host, port,
                                             credential, ...) {
  .test_env$vnc_start_calls <- .test_env$vnc_start_calls + 1L
  .test_env$last_vnc <- list(session_id = session_id, host = host,
                             port = port, credential = credential)
  list(token = paste0(session_id, ": 127.0.0.1:15001"),
       target = "127.0.0.1:15001")
}

# --- type mapping: deprecated aliases -> canonical; vnc is real ------------
g <- cops_console_start("node01", "bmc_web", actor = "operator",
                        auth_session = "valid-session")
expect(identical(g$console_type, "bmc_web") && grepl("^bmc_web_", g$session_id),
       "bmc_web console type is canonical")
expect(identical(.test_env$last_x_ip, "10.0.0.40"),
       "the embedded session targets the verified BMC endpoint")
# Backend dispatch proof: OPEN BMC used the BMC Web X launcher and must
# never touch the VNC launcher.
expect(identical(.test_env$x_start_calls, 1L) &&
       identical(.test_env$vnc_start_calls, 0L),
       "OPEN BMC invokes the BMC Web launcher, never the VNC launcher")

g2 <- cops_console_start("node01", "vnc", actor = "operator",
                         auth_session = "valid-session")
expect(identical(g2$console_type, "vnc") && grepl("^vnc_", g2$session_id),
       "vnc is the canonical console type — a real native VNC session")
# Backend dispatch proof: VNC went through the VNC X-session launcher and
# must never touch the Chromium BMC Web launcher.
expect(identical(.test_env$vnc_start_calls, 1L) &&
       identical(.test_env$x_start_calls, 1L),
       "VNC CONSOLE invokes the VNC launcher, never the BMC Web launcher")
expect(identical(.test_env$last_vnc$host, "10.0.0.40") &&
       identical(.test_env$last_vnc$port, 5901L),
       "the VNC launcher receives the verified BMC endpoint + configured port")
expect(identical(.test_env$last_vnc$credential, "vnc-secret-resolved"),
       "the VNC secret resolves server-side into the launcher only")
expect(identical(g2$console_label, "VNC Console"),
       "vnc session carries the VNC Console label")
expect(identical(g$console_label, "BMC Web"),
       "bmc_web session carries the BMC Web label")

# Deprecated "kvm" resolves to the VNC console (same session type) — and
# never to bmc_web.
g_kvm <- cops_console_start("node01", "kvm", actor = "operator",
                            auth_session = "valid-session")
expect(identical(g_kvm$console_type, "vnc") &&
         grepl("^vnc_", g_kvm$session_id),
       "deprecated 'kvm' type maps to the vnc console")
expect(identical(.test_env$vnc_start_calls, 2L) &&
       identical(.test_env$x_start_calls, 1L),
       "deprecated 'kvm' reaches the VNC launcher, never the BMC Web launcher")

g3 <- cops_console_start("node01", "idrac", actor = "operator",
                         auth_session = "valid-session")
expect(identical(g3$console_type, "bmc_web"),
       "deprecated 'idrac' type maps to bmc_web")
g4 <- cops_console_start("node01", "bmc", actor = "operator",
                         auth_session = "valid-session")
expect(identical(g4$console_type, "bmc_web"),
       "deprecated 'bmc' type maps to bmc_web")

# Session coexistence: same node, different console types — distinct session
# ids and no eviction of the bmc_web grant when vnc opens.
expect(!identical(g$session_id, g2$session_id),
       "bmc_web and vnc sessions for one node coexist (node+type keying)")

# --- endpoint resolution failure is honest ----------------------------------
bad <- tryCatch({
  cops_console_start("darknode", "bmc_web", actor = "operator",
                     auth_session = "valid-session")
  FALSE
}, error = function(e) grepl("no verified BMC endpoint", conditionMessage(e),
                             fixed = TRUE))
expect(bad, "a node without a verified BMC endpoint cannot open the console")

# --- VNC requires explicit configuration — never vendor/BMC inference -------
# An unconfigured asset fails with vnc_not_configured; a legacy "kvm"
# request on the same asset fails identically and never degrades to bmc_web.
.test_env$vnc_ok <- FALSE
x_before <- .test_env$x_start_calls
bad2 <- tryCatch({
  cops_console_start("node01", "vnc", actor = "operator",
                     auth_session = "valid-session")
  FALSE
}, error = function(e) grepl("vnc_not_configured", conditionMessage(e),
                             fixed = TRUE))
expect(bad2, "VNC console refuses when no VNC profile is configured")
bad3 <- tryCatch({
  cops_console_start("node01", "kvm", actor = "operator",
                     auth_session = "valid-session")
  FALSE
}, error = function(e) grepl("vnc_not_configured", conditionMessage(e),
                             fixed = TRUE))
expect(bad3, "legacy 'kvm' fails vnc_not_configured — never maps to bmc_web")
expect(identical(.test_env$x_start_calls, x_before),
       "an unconfigured VNC asset never reaches the BMC Web launcher")
.test_env$vnc_ok <- TRUE
vnc_direct <- cops_console_start_vnc("node01", "sess-vnc-direct")
expect(identical(.test_env$last_vnc$session_id, "sess-vnc-direct") &&
       identical(.test_env$last_vnc$host, "10.0.0.40"),
       "cops_console_start_vnc resolves endpoint+secret server-side")
expect(identical(.test_env$x_start_calls, x_before),
       "a VNC start never reaches the BMC Web launcher")

# Static guard: the VNC start path never calls the BMC Web launcher —
# this is the regression check for the shared-payload bug.  Extract the
# whole function body (def line to the next top-level function).
zz_lines <- readLines(file.path(base, "R", "zz_console.R"), warn = FALSE)
fn_start <- grep("^cops_console_start_vnc <- function", zz_lines)[1L]
fn_end <- grep("^[a-zA-Z_.]+ <- function", zz_lines)
fn_end <- min(fn_end[fn_end > fn_start]) - 1L
vnc_fn <- paste(grep("^\\s*#", zz_lines[fn_start:fn_end],
                     value = TRUE, invert = TRUE), collapse = "\n")
expect(grepl("cops_console_start_x_session_vnc", vnc_fn, fixed = TRUE),
       "VNC start dispatches the dedicated VNC X-session launcher")
expect(!grepl("x_session_bmc|start_bmc_web|chromium", vnc_fn),
       "cops_console_start_vnc never invokes the BMC Web/Chromium launcher")

# The deprecated KVM start functions are thin wrappers over the VNC start —
# never a second implementation, never the BMC Web launcher.
kvm_fn_start <- grep("^cops_console_start_bmc_kvm <- function", zz_lines)[1L]
kvm_fn_end <- grep("^[a-zA-Z_.]+ <- function", zz_lines)
kvm_fn_end <- min(kvm_fn_end[kvm_fn_end > kvm_fn_start]) - 1L
kvm_fn <- paste(grep("^\\s*#", zz_lines[kvm_fn_start:kvm_fn_end],
                     value = TRUE, invert = TRUE), collapse = "\n")
expect(grepl("cops_console_start_vnc", kvm_fn, fixed = TRUE) &&
       !grepl("x_session_bmc|x_session_url|start_bmc_web", kvm_fn),
       "deprecated cops_console_start_bmc_kvm delegates to the VNC start")

# --- deprecated start functions are thin aliases -----------------------------
src <- paste(zz_lines, collapse = "\n")
expect(grepl("cops_console_start_idrac <- function(node, session_id) {\n  cops_console_start_bmc_web(node, session_id)",
             src, fixed = TRUE) ||
       grepl("cops_console_start_idrac.*cops_console_start_bmc_web", src),
       "cops_console_start_idrac is an alias to the generic bmc_web start")
expect(grepl("cops_console_start_kvm <- function(node, session_id) {\n  cops_console_start_vnc(node, session_id)",
             src, fixed = TRUE),
       "cops_console_start_kvm is an alias to the canonical vnc start")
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
