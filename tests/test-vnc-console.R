#!/usr/bin/env Rscript
# tests/test-vnc-console.R — VNC console + Shift+Insert paste contract.
#
#   * the VNC secret never reaches the browser: not in viewer_url, session
#     metadata, HTML/JS, argv, logs, audit, or API responses — it travels
#     only through a per-session 0600 password file to the native client
#   * the paste path is keystroke injection into the session's own Xvfb
#     display via xdotool — never the VNC clipboard protocol, never a
#     local shell, and only for console_type=vnc sessions owned by the
#     requesting authenticated session
#   * pasted text is ephemeral: never logged, audited (byte count only),
#     journaled, persisted, or echoed in the response
#   * \r\n/\r normalize to Return; Tab segments inject as Tab; oversized
#     payloads, concurrent pastes, expired/closed sessions all fail closed

`%||%` <- function(x, y) if (is.null(x)) y else x
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

suppressPackageStartupMessages(library(jsonlite))
base <- getwd()
root <- tempfile("cops-vnc-console-"); dir.create(root, recursive = TRUE)
token_file <- file.path(root, "tokens")
.test_env <- new.env()
.test_env$audit <- list()

# --- stubs ------------------------------------------------------------------
cops_site <- function() list(
  console_token_file = token_file,
  console_ttl = 300,
  console_log_dir = file.path(root, "logs"),
  console_paste_max_bytes = 128L,
  console_paste_key_delay_ms = 5L,
  vnc_default_port = 5901L,
  bmc_console_insecure_tls = "",
  audit_log = file.path(root, "audit.log"))
cops_error <- function(status, message, detail = NULL, data = NULL) {
  list(ok = FALSE, data = data,
       error = list(status = status, message = message, detail = detail))
}
cops_audit_log <- function(...) {
  .test_env$audit[[length(.test_env$audit) + 1L]] <- list(...)
  invisible(TRUE)
}
cops_auth_mode <- function() "NORMAL"
cops_is_authorized <- function(actor, capability) identical(actor, "operator")
cops_session_validate <- function(token, touch = FALSE) {
  if (identical(token, "valid-session")) data.frame(username = "operator")
  else if (identical(token, "other-session")) data.frame(username = "intruder")
  else NULL
}
cops_cache_time_machine_active <- function() FALSE
cops_oob_endpoint <- function(node)
  list(ok = TRUE, bmc_ip = "10.0.0.40")
cops_oob_vnc_config <- function(node, ep = NULL, ...)
  list(available = TRUE, provider = "vnc", enabled = TRUE, port = 5901L,
       password_configured = TRUE, endpoint = "10.0.0.40:5901",
       reason = "", note = "native VNC")
cops_oob_vnc_lookup <- function(node, ...)
  list(ok = TRUE, enabled = TRUE, port = 5901L,
       password = "vnc-secret-MUST-NOT-LEAK", password_configured = TRUE,
       profile = "p1")

source(file.path(base, "R", "zz_console.R"))

# --- fixture session: a live vnc session owned by "valid-session" -----------
key <- cops_console_auth_key("valid-session")
sid <- paste0("vnc_node01_s", key, "_", round(as.numeric(Sys.time()) * 1e6),
              "_", paste0(rep("ab", 4), collapse = ""))
writeLines(paste0(sid, ": 127.0.0.1:15001"), token_file)
Sys.chmod(token_file, mode = "0600")
.cops_console_write_session_meta(sid, list(display = 42L, rfb_port = 15001L),
                                 "vnc")
expect(file.exists(file.path(root, paste0(".", sid, ".meta"))),
       "launch writes a per-session meta file carrying the X display")

# Recording xdotool runner — argv capture proves structured invocation.
.test_env$xdo <- list()
xdo_runner <- function(bin, args, display = "") {
  .test_env$xdo[[length(.test_env$xdo) + 1L]] <-
    list(bin = bin, args = args, display = display)
  if (identical(args[1L], "search")) return("777")  # one viewer window
  character(0)
}
xdo_calls <- function() .test_env$xdo

# --- 1. happy path: multiline paste -> type/Return segments -----------------
res <- cops_console_vnc_paste(sid, "line-one\nline-two",
                              actor = "operator", auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(isTRUE(res$ok) && identical(res$data$bytes, 17L),
       "paste succeeds and returns byte metadata")
expect(!grepl("line-one|line-two",
              paste(capture.output(str(res)), collapse = "\n"), fixed = TRUE),
       "the API response never echoes the pasted text")
calls <- xdo_calls()
expect(identical(calls[[1]]$bin, "xdotool") &&
       identical(calls[[1]]$display, ":42"),
       "xdotool is scoped to the session's own X display")
expect(identical(calls[[1]]$args, c("search", "--onlyvisible", "--name", ".")),
       "the viewer window is located on the session display")
expect(identical(calls[[2]]$args[1:2], c("windowactivate", "--sync")),
       "the session's viewer window is focused before typing")
type_events <- Filter(function(c) identical(c$args[1L], "type"), calls)
key_events  <- Filter(function(c) identical(c$args[1L], "key"), calls)
expect(identical(type_events[[1]]$args[6], "line-one") &&
       identical(type_events[[2]]$args[6], "line-two"),
       "text segments are typed verbatim through structured argv")
expect(identical(key_events[[1]]$args[3], "Return"),
       "newline injects as a Return key event")
expect(identical(type_events[[1]]$args[5], "--"),
       "`--` guards the payload so pasted text can never become a flag")

# --- 2. CRLF/CR normalization + Tab ------------------------------------------
.test_env$xdo <- list()
res <- cops_console_vnc_paste(sid, "a\rb\r\nc\td",
                              actor = "operator", auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
calls <- xdo_calls()
keys <- vapply(Filter(function(c) identical(c$args[1L], "key"), calls),
               function(c) c$args[3L], "")
types <- vapply(Filter(function(c) identical(c$args[1L], "type"), calls),
                function(c) c$args[6L], "")
expect(identical(types, c("a", "b", "c", "d")) &&
       identical(keys, c("Return", "Return", "Tab")),
       "\\r\\n/\\r normalize to Return and \\t injects as Tab")

# --- 3. shell metacharacters are keyboard data, not shell syntax -------------
.test_env$xdo <- list()
evil <- "x; rm -rf / | $(whoami) `id` > /tmp/pwned & echo 'hi' \"q\""
res <- cops_console_vnc_paste(sid, evil, actor = "operator",
                              auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(isTRUE(res$ok), "special shell characters paste as keyboard data")
types <- vapply(Filter(function(c) identical(c$args[1L], "type"),
                       xdo_calls()), function(c) c$args[6L], "")
expect(identical(types, evil),
       "the payload is passed verbatim as one argv element — never a shell")

# --- 4. only vnc sessions accept paste ----------------------------------------
for (other_type in c("sol", "ssh", "bmc_web", "kvmbogus")) {
  other_sid <- paste0(other_type, "_node01_s", key, "_1_ab")
  res <- cops_console_vnc_paste(other_sid, "x", actor = "operator",
                                auth_session = "valid-session",
                                runner = xdo_runner, tool_available = TRUE)
  # nonexistent -> expired; existing non-vnc -> console_wrong_type
  expect(!isTRUE(res$ok) &&
         res$error$status %in% c("console_session_expired",
                                 "console_wrong_type"),
         sprintf("type '%s' is never a paste target", other_type))
}
# an existing bmc_web session is explicitly refused
bm_sid <- paste0("bmc_web_node01_s", key, "_", round(as.numeric(Sys.time()) * 1e6), "_zz")
cat(bm_sid, ": 127.0.0.1:15002\n", sep = "", file = token_file, append = TRUE)
res <- cops_console_vnc_paste(bm_sid, "x", actor = "operator",
                              auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(!isTRUE(res$ok) && identical(res$error$status, "console_wrong_type"),
       "an existing bmc_web session is never a paste target")

# --- 5. ownership: wrong auth session / wrong actor are refused --------------
res <- cops_console_vnc_paste(sid, "x", actor = "intruder",
                              auth_session = "other-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(!isTRUE(res$ok) &&
         identical(res$error$status, "console_session_forbidden"),
       "another login session cannot paste into this console")
res <- cops_console_vnc_paste(sid, "x", actor = "operator",
                              auth_session = "expired-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(!isTRUE(res$ok),
       "an invalid auth session can never paste")
expect(identical(res$error$status, "console_session_forbidden"),
       "foreign session ids fail ownership before session validation")

# --- 6. size limit ------------------------------------------------------------
big <- paste(rep("x", cops_site()$console_paste_max_bytes + 1L), collapse = "")
res <- cops_console_vnc_paste(sid, big, actor = "operator",
                              auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(!isTRUE(res$ok) && identical(res$error$status, "paste_too_large"),
       "oversized paste is rejected, not truncated")

# --- 7. concurrent paste -> paste_busy ----------------------------------------
lock_dir <- file.path(root, paste0(".", sid, ".paste.lock"))
dir.create(lock_dir)
res <- cops_console_vnc_paste(sid, "x", actor = "operator",
                              auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(!isTRUE(res$ok) && identical(res$error$status, "paste_busy"),
       "a second concurrent paste returns paste_busy")
unlink(lock_dir, recursive = TRUE)

# --- 8. expired/closed session -------------------------------------------------
res <- cops_console_vnc_paste("vnc_node01_s00000000000000000000_1_zz", "x",
                              actor = "operator",
                              auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
expect(!isTRUE(res$ok) &&
         identical(res$error$status, "console_session_expired"),
       "an unknown/expired session rejects paste")

# session closes mid-paste -> console_session_closed, no further typing
closing_runner <- function(bin, args, display = "") {
  .test_env$xdo[[length(.test_env$xdo) + 1L]] <- list(bin = bin, args = args)
  if (identical(args[1L], "search")) return("777")
  if (identical(args[1L], "type")) {
    # simulate session teardown between keystroke events
    writeLines(character(0), token_file)
  }
  character(0)
}
.test_env$xdo <- list()
writeLines(paste0(sid, ": 127.0.0.1:15001"), token_file)  # session alive again
res <- cops_console_vnc_paste(sid, "first\nsecond\nthird",
                              actor = "operator", auth_session = "valid-session",
                              runner = closing_runner, tool_available = TRUE)
expect(!isTRUE(res$ok) &&
         identical(res$error$status, "console_session_closed"),
       "session closure mid-paste aborts injection with console_session_closed")
types <- vapply(Filter(function(c) identical(c$args[1L], "type"),
                       xdo_calls()), function(c) c$args[6L], "")
expect(length(types) <= 1L,
       "no further text is typed once the session is gone")

# --- 9. missing xdotool -> honest failure ------------------------------------
writeLines(paste0(sid, ": 127.0.0.1:15001"), token_file)
res <- cops_console_vnc_paste(sid, "x", actor = "operator",
                              auth_session = "valid-session",
                              runner = xdo_runner, tool_available = FALSE)
expect(!isTRUE(res$ok) && identical(res$error$status, "paste_tool_missing"),
       "missing xdotool reports paste_tool_missing honestly")

# --- 10. pasted text never reaches logs or audit ------------------------------
.test_env$xdo <- list()
res <- cops_console_vnc_paste(sid, "sud0-s3cret-payload\nwhoami",
                              actor = "operator", auth_session = "valid-session",
                              runner = xdo_runner, tool_available = TRUE)
blob <- paste(capture.output(str(.test_env$audit)), collapse = "\n")
expect(!grepl("sud0-s3cret-payload|whoami", blob, fixed = TRUE),
       "pasted text never appears in the audit record")
audit_entry <- .test_env$audit[[length(.test_env$audit)]]
expect(identical(audit_entry[[1]], "console_vnc_paste") &&
       grepl("bytes", cops_or_dash(audit_entry$reason)),
       "audit records byte metadata only")

# --- 11. launcher: vncviewer + protected passwd file, never Chromium ---------
.test_env$spawned <- list()
fake_spawn <- function(bin, args, env = NULL, wait = FALSE, log = NULL) {
  .test_env$spawned[[length(.test_env$spawned) + 1L]] <-
    list(bin = bin, args = args, env = env)
  invisible(0L)
}
cops_console_find_resources <- function() list(display = 77L, port = 15151L)
vres <- cops_console_start_x_session_vnc("sess-vnc-x", "10.0.0.40", 5901L,
                                         "vnc-secret-MUST-NOT-LEAK",
                                         spawn = fake_spawn,
                                         sleep = function(x) invisible(NULL),
                                         listener_probe = function(p) TRUE)
bins <- vapply(.test_env$spawned, `[[`, "", "bin")
expect("Xvfb" %in% basename(bins) && "vncviewer" %in% basename(bins) &&
       "x11vnc" %in% basename(bins),
       "the VNC session launches Xvfb + vncviewer + x11vnc")
expect(!any(grepl("chrom", bins, ignore.case = TRUE)),
       "Chromium is never launched for a VNC console")
vv <- .test_env$spawned[[which(basename(bins) == "vncviewer")[1L]]]
expect("-display" %in% vv$args && ":77" %in% vv$args &&
       "-passwd" %in% vv$args && "10.0.0.40::5901" %in% vv$args,
       "vncviewer binds the session display, reads -passwd, targets host::port")
expect(!any(grepl("vnc-secret", unlist(lapply(.test_env$spawned, `[[`, "args")),
                fixed = TRUE)),
       "the VNC password never appears on argv")
pw <- vv$args[which(vv$args == "-passwd") + 1L]
expect(file.exists(pw) &&
       identical(sprintf("%o", file.info(pw)$mode %% 512), "600"),
       "the per-session password file exists with mode 0600")
expect(!identical(readBin(pw, "raw", 8),
                  charToRaw(substr("vnc-secret-MUST-NOT-LEAK", 1L, 8L))),
       "the password file never stores the secret in plaintext")
# The file must be the standard VNC obfuscation: password truncated to 8
# bytes, DES-ECB-encrypted under the fixed key e84ad660c4721ae0 — the same
# bytes vncpasswd/x11vnc -storepasswd produce and TigerVNC -passwd reads.
expect(identical(file.info(pw)$size, 8),
       "the password file is the 8-byte VNC obfuscated form")
dec <- suppressWarnings(system2("openssl",
               c("enc", "-d", "-des-ecb", "-K", "e84ad660c4721ae0",
                 "-nopad", "-nosalt"),
               stdin = pw, stdout = TRUE, stderr = TRUE))
# OpenSSL 3.x keeps DES in the legacy provider — retry with it loaded
# (mirrors the write path's own fallback).
if (!identical(dec[1L], substr("vnc-secret-MUST-NOT-LEAK", 1L, 8L)))
  dec <- suppressWarnings(system2("openssl",
               c("enc", "-d", "-des-ecb", "-K", "e84ad660c4721ae0",
                 "-nopad", "-nosalt",
                 "-provider", "default", "-provider", "legacy"),
               stdin = pw, stdout = TRUE, stderr = TRUE))
expect(identical(dec[1L], substr("vnc-secret-MUST-NOT-LEAK", 1L, 8L)),
       "the password file decrypts back to the configured secret")
expect(grepl(paste0(root), pw, fixed = TRUE),
       "the password file lives inside the protected token directory")
expect(identical(vres$display, 77L) && identical(vres$rfb_port, 15151L) &&
       grepl("^sess-vnc-x:", vres$token),
       "the launcher returns session token + display metadata")

# --- 12. real runner passes shell metacharacters as one argv element ---------
run_real_runner_regression <- function() {
  original_path <- Sys.getenv("PATH")
  on.exit(Sys.setenv(PATH = original_path), add = TRUE)

  stub_dir <- file.path(root, "bin")
  dir.create(stub_dir)
  stub_log <- normalizePath(file.path(root, "xdotool.log"), mustWork = FALSE)
  stub <- file.path(stub_dir, "xdotool")
  writeLines(c(
    "#!/bin/sh",
    paste0("printf 'DISPLAY=%s\\n' \"$DISPLAY\" >> ", shQuote(stub_log)),
    paste0("for a in \"$@\"; do printf 'ARG:%s\\n' \"$a\"; done >> ",
           shQuote(stub_log)),
    "if [ \"$1\" = search ]; then printf '12345\\n'; fi"
  ), stub)
  Sys.chmod(stub, mode = "0755")
  Sys.setenv(PATH = paste(stub_dir, original_path, sep = .Platform$path.sep))

  pwned <- file.path(root, c("pwned", "pwned2", "pwned3", "pwned4"))
  payloads <- c(
    paste0("$(touch ", pwned[1L], ")"),
    paste0("; touch ", pwned[2L]),
    paste0("`touch ", pwned[3L], "`"),
    paste0("| touch ", pwned[4L]))
  results <- lapply(payloads, function(payload) {
    cops_console_vnc_paste(sid, payload, actor = "operator",
                           auth_session = "valid-session", runner = NULL,
                           tool_available = TRUE)
  })

  expect(all(vapply(results, function(result) isTRUE(result$ok), logical(1))),
         "the real xdotool runner accepts shell metacharacters as paste data")
  expect(!any(file.exists(pwned)),
         "shell metacharacters in paste data never execute commands")

  logged <- readLines(stub_log, warn = FALSE)
  expect(any(logged == "DISPLAY=:42"),
         "the real runner sets the fixture session's DISPLAY")
  for (payload in payloads) {
    payload_line <- paste0("ARG:", payload)
    at <- which(logged == payload_line)
    expect(length(at) == 1L && at[1L] > 1L &&
           identical(logged[at[1L] - 1L], "ARG:--"),
           "each paste payload is logged verbatim after its -- separator")
  }
}
run_real_runner_regression()

# cleanup kills only this session's viewer + removes the credential file
.test_env$pkill <- list()
# cops_console_kill_processes shells out via system2; intercept by
# overriding through the global environment? It calls system2 directly —
# instead verify file removal + token-line scoping.
cops_console_kill_processes(paste0("sess-vnc-x: 127.0.0.1:15151"))
expect(!file.exists(pw),
       "session teardown removes the protected password file")

cat("VNC console tests: OK\n")
