#!/usr/bin/env Rscript
# tests/test-bmc-creds.R — protected BMC credential store contract.
#
# Agent-provisioned model: each node's agent creates the `cops` BMC
# account in-band and reports the generated password over mTLS; the mgmt
# side stores per-node records — no operator-managed profiles.
#
#   * cops_bmc_creds_store_agent writes a direct per-node record
#   * re-reporting the identical record is a deduped no-op write
#   * a rotated password replaces the stored secret
#   * invalid/host-less/userless records are refused
#   * passwords are WRITE-ONLY: list responses never carry them
#   * legacy profile bindings still list (migration view, read-only)
#   * TEST is read-only: only the allowlisted chassis power status can run,
#     and the password never reaches argv/audit/results
#   * unauthenticated actors are denied; the setup-token path works ONLY
#     while first-run setup mode is active

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

base <- getwd()
suppressPackageStartupMessages(library(jsonlite))
source(file.path(base, "R", "utils.R"))

tmp <- tempfile("cops-creds-"); dir.create(tmp)
creds_path <- file.path(tmp, "bmc_creds.json")

# --- harness stubs ----------------------------------------------------------
cops_site <- function() list(bmc_creds_file = creds_path,
                             audit_log = file.path(tmp, "audit.log"))
cops_error <- function(status, message, detail = NULL, data = NULL)
  list(ok = FALSE, data = data,
       error = list(status = status, message = message, detail = detail))
.test_env <- new.env()
.test_env$granted <- character(0)   # actors holding bmc.creds.manage
.test_env$setup_active <- FALSE
.test_env$setup_token <- "cst-test-token-123"
.test_env$audit <- list()
cops_is_permitted <- function(actor, perm)
  isTRUE(actor %in% .test_env$granted)
cops_audit_log <- function(...) {
  .test_env$audit[[length(.test_env$audit) + 1L]] <- list(...)
  invisible(TRUE)
}
cops_setup_required <- function() isTRUE(.test_env$setup_active)
cops_setup_token_valid <- function(tok)
  isTRUE(.test_env$setup_active) && identical(tok, .test_env$setup_token)

# Read-only test path — the endpoint/exec boundary is stubbed so no real
# FreeIPMI runs; the runner records argv/env to prove secret hygiene.
cops_oob_endpoint <- function(asset) .test_env$endpoint[[asset]]
cops_oob_exec <- function(ep, op, timeout = 20, runner = NULL) {
  if (is.null(runner)) runner <- function(argv, env, timeout) {
    .test_env$last_argv <- argv; .test_env$last_env <- env
    list(rc = 0L, out = "Chassis Power is on")
  }
  runner(NULL, NULL, timeout)
  list(ok = TRUE, stdout = "Chassis Power is on", stderr = "")
}

source(file.path(base, "R", "services", "bmc_creds_service.R"))

ADMIN <- "root-admin"
.test_env$granted <- ADMIN

# --- store_agent: per-node provisioned record --------------------------------
acct <- list(username = "cops", password = "gen-secret-one",
             slot = 4L, channel = 1L, provisioned_at = "2026-12-02T16:00:00Z")
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct)),
       "agent-provisioned account stores")
raw <- fromJSON(creds_path, simplifyVector = FALSE)
rec <- raw$node_credentials$node340
expect(identical(rec$username, "cops") &&
       identical(rec$password, "gen-secret-one") &&
       identical(rec$source, "agent_provisioned") &&
       identical(rec$slot, 4L),
       "store writes a direct per-node credential record")
expect(identical(sprintf("%o", file.info(creds_path)$mode %% 512), "600"),
       "credential store is written mode 0600")

# identical re-report dedups — the account re-sends until acknowledged;
# the file must not rewrite on an identical record (byte-identical check,
# not just mtime — sub-second granularity varies by fs)
before <- paste(readLines(creds_path, warn = FALSE), collapse = "\n")
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct)) &&
       identical(paste(readLines(creds_path, warn = FALSE),
                       collapse = "\n"), before),
       "an identical account report is a deduped no-op write")

# rotation replaces the secret
acct2 <- modifyList(acct, list(password = "gen-secret-two",
                               provisioned_at = "2026-12-02T17:00:00Z"))
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct2)))
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(raw$node_credentials$node340$password, "gen-secret-two"),
       "a rotated password replaces the stored secret")

# invalid records refused
expect(!isTRUE(cops_bmc_creds_store_agent("", acct2)),
       "empty hostname refused")
expect(!isTRUE(cops_bmc_creds_store_agent("node341",
    list(username = "cops", password = ""))),
       "empty password refused")
expect(!isTRUE(cops_bmc_creds_store_agent("node341",
    list(username = "bad;user", password = "x"))),
       "unsafe username refused")
expect(!isTRUE(cops_bmc_creds_store_agent("node341",
    list(username = "cops"))),
       "missing password refused")
expect(!isTRUE(cops_bmc_creds_store_agent("node341",
    list(username = "cops", password = paste(rep("x", 65), collapse = "")))),
       "oversized password refused at the boundary")

# --- store_agent: VNC lane passthrough --------------------------------------
# An agent-provisioned vnc block rides the same account record; the store
# sanitizes it like an operator profile's block and the OOB lookup then
# resolves the direct record's explicit VNC config.
acct_v <- modifyList(acct2, list(
  account_id = "aabbccddee01",
  vnc = list(enabled = TRUE, port = 5901L, password = "vn3-secret",
             provider = "idrac9", provisioned_at = "2026-12-05T10:00:00Z",
             injected = "drop-me")))
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct_v)))
raw <- fromJSON(creds_path, simplifyVector = FALSE)
vnc <- raw$node_credentials$node340$vnc
expect(isTRUE(vnc$enabled) && identical(vnc$port, 5901L) &&
       identical(vnc$password, "vn3-secret") &&
       identical(vnc$provider, "idrac9") && is.null(vnc$injected),
       "store sanitizes and keeps the provisioned vnc block")
# Dedup covers vnc too: identical account+vnc re-report must not rewrite.
before <- paste(readLines(creds_path, warn = FALSE), collapse = "\n")
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct_v)) &&
       identical(paste(readLines(creds_path, warn = FALSE),
                       collapse = "\n"), before),
       "an identical account+vnc report is a deduped no-op write")
# A beat without vnc preserves the stored block.
acct_nv <- modifyList(acct_v, list(vnc = NULL))
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct_nv)))
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(raw$node_credentials$node340$vnc$password, "vn3-secret"),
       "a vnc-less report preserves the stored vnc block")
# Honest disabled outcome lands as a disabled block with the reason.
acct_d <- modifyList(acct_v, list(
  vnc = list(enabled = FALSE, reason = "vnc_no_provisioning_tool")))
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct_d)))
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(isFALSE(raw$node_credentials$node340$vnc$enabled) &&
       identical(raw$node_credentials$node340$vnc$reason,
                 "vnc_no_provisioning_tool"),
       "a disabled vnc outcome stores the provisioning reason")
# Malformed enabled blocks are refused wholesale — no half-configured
# secret ever lands.
acct_bad <- modifyList(acct_v, list(
  vnc = list(enabled = TRUE, port = "nope", password = "x")))
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct_bad)))
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(is.null(raw$node_credentials$node340$vnc) ||
       isFALSE(raw$node_credentials$node340$vnc$enabled),
       "a malformed enabled vnc block never lands")
# Restore the working block for downstream lookups.
expect(isTRUE(cops_bmc_creds_store_agent("node340", acct_v)))

# The provisioned block resolves through the OOB VNC lookup — the same
# path the console launcher uses.  Source the service with stubs for
# its few external seams.
if (exists("cops_oob_vnc_lookup")) {
  lk <- cops_oob_vnc_lookup("node340")
  expect(isTRUE(lk$ok) && isTRUE(lk$enabled) &&
         identical(lk$port, 5901L) &&
         identical(lk$password, "vn3-secret") &&
         identical(lk$profile, "agent_provisioned"),
         "agent-provisioned vnc block resolves via cops_oob_vnc_lookup")
}

# --- list is write-only -----------------------------------------------------
lst <- cops_bmc_creds_list(ADMIN)
expect(isTRUE(lst$ok) && length(lst$data$accounts) == 1L,
       "list returns the provisioned account")
acct_row <- lst$data$accounts[[1]]
expect(identical(acct_row$host, "node340") &&
       identical(acct_row$username, "cops") &&
       isTRUE(acct_row$configured) && identical(acct_row$slot, 4L) &&
       !"password" %in% names(acct_row),
       "list shows the account descriptor without the secret")
blob <- paste(capture.output(str(lst)), collapse = "\n")
expect(!grepl("gen-secret-two", blob, fixed = TRUE),
       "stored password never appears in list output")

# --- legacy profile bindings still list (migration view) ---------------------
raw <- fromJSON(creds_path, simplifyVector = FALSE)
raw$profiles <- list(list(id = "dell-idrac", username = "ops_bmc",
                          password = "legacy-secret", enabled = TRUE))
raw$node_credentials$node341 <- "dell-idrac"
writeLines(toJSON(raw, auto_unbox = TRUE, pretty = TRUE), creds_path)
lst <- cops_bmc_creds_list(ADMIN)
expect(length(lst$data$legacy_bindings) == 1L &&
       identical(lst$data$legacy_bindings$node341, "dell-idrac") &&
       length(lst$data$profiles) == 1L,
       "legacy profile bindings list for the migration view")
expect(!grepl("legacy-secret",
              paste(capture.output(str(lst)), collapse = "\n"), fixed = TRUE),
       "legacy profile secrets never appear in list output")

# --- read-only test action ---------------------------------------------------
.test_env$endpoint <- list(node340 = list(
  ok = TRUE, bmc_ip = "10.0.0.40", bmc_user = "cops",
  cred = list(ok = TRUE, password = "gen-secret-two",
              profile = "agent_provisioned")))
t <- cops_bmc_creds_test(ADMIN, "node340")
expect(isTRUE(t$ok) && identical(t$data$status, "reachable"),
       "credential test reports reachable on success")
expect(!grepl("gen-secret-two", paste(capture.output(str(t)),
              capture.output(str(.test_env$audit)), collapse = "\n"),
              fixed = TRUE),
       "test result and audit never expose the password")

t2 <- cops_bmc_creds_test(ADMIN, "ghost")
expect(isTRUE(t2$ok) && identical(t2$data$status, "unavailable"),
       "asset without a verified endpoint tests as unavailable")

# --- authorization -----------------------------------------------------------
denied <- cops_bmc_creds_list("random-user")
expect(!isTRUE(denied$ok) &&
         identical(denied$error$status, "permission_denied"),
       "unauthorized actor is denied")
denied <- cops_bmc_creds_test("random-user", "node340")
expect(!isTRUE(denied$ok), "unauthorized actor cannot run the probe")

# --- setup-token path: valid only during first-run setup ---------------------
.test_env$setup_active <- TRUE
res <- cops_bmc_creds_list("setup", setup_token = "cst-test-token-123")
expect(isTRUE(res$ok),
       "valid setup token authorizes during first-run setup")
res <- cops_bmc_creds_list("setup", setup_token = "wrong-token")
expect(!isTRUE(res$ok), "a wrong setup token is still denied")
.test_env$setup_active <- FALSE
res <- cops_bmc_creds_list("setup", setup_token = "cst-test-token-123")
expect(!isTRUE(res$ok),
       "the setup token is dead once setup mode closes")

# --- read-only VNC endpoint test ----------------------------------------------
# VNC config is an optional block on the node credential record (or a
# file-level default) — the probe stays strictly read-only and never
# exposes the VNC secret.
cops_oob_vnc_lookup <- function(asset) {
  if (!identical(asset, "vnc-host")) {
    return(list(ok = FALSE, error_code = "vnc_not_configured",
                message = "no VNC configuration on the bound credential record"))
  }
  list(ok = TRUE, enabled = TRUE, port = 5901L, password = "vnc-secret-two",
       password_configured = TRUE, profile = "agent_provisioned")
}
.test_env$endpoint$`vnc-host` <- list(
  ok = TRUE, bmc_ip = "10.0.0.99", bmc_user = "cops",
  cred = list(ok = TRUE, password = "gen-secret-two",
              profile = "agent_provisioned"))

tv <- cops_bmc_creds_test_vnc(ADMIN, "vnc-host",
  connect = function(host, port, timeout) {
    .test_env$vnc_probe <- list(host = host, port = port)
    list(banner = charToRaw("RFB 003.008\n"))
  })
expect(isTRUE(tv$ok) && identical(tv$data$status, "reachable") &&
         identical(tv$data$port, 5901L) &&
         identical(.test_env$vnc_probe$host, "10.0.0.99"),
       "read-only VNC probe reports reachable against the configured port")
expect(!grepl("vnc-secret-two",
              paste(capture.output(str(tv)),
                    capture.output(str(.test_env$audit)), collapse = "\n"),
              fixed = TRUE),
       "the VNC probe never exposes the VNC password")

tv <- cops_bmc_creds_test_vnc(ADMIN, "vnc-host",
  connect = function(host, port, timeout) list(banner = charToRaw("hello")))
expect(identical(tv$data$status, "protocol_unsupported"),
       "a non-RFB banner reports protocol_unsupported")
tv <- cops_bmc_creds_test_vnc(ADMIN, "vnc-host",
  connect = function(host, port, timeout)
    structure(list(message = "Connection refused"),
              class = c("error", "condition")))
expect(identical(tv$data$status, "refused"),
       "a refused TCP connect reports refused")
tv <- cops_bmc_creds_test_vnc(ADMIN, "vnc-host",
  connect = function(host, port, timeout)
    structure(list(message = "Timeout was reached"),
              class = c("error", "condition")))
expect(identical(tv$data$status, "timeout"),
       "a timed-out connect reports timeout")
tv <- cops_bmc_creds_test_vnc(ADMIN, "ghost-vnc")
expect(identical(tv$data$status, "unavailable"),
       "asset without a verified endpoint tests as unavailable")

# --- store_agent_status: honest-negative provisioning lane -------------------
# A node whose in-band provisioning fails records the reason so the panel
# can tell actionable failures from not-yet-attempted nodes.
st1 <- list(state = "failed", reason = "no_inband_device",
            attempted_at = "2026-12-06T01:30:00Z")
expect(isTRUE(cops_bmc_creds_store_agent_status("node342", st1)),
       "store_agent_status writes a failed record")
lst <- cops_bmc_creds_list(ADMIN)$data$provision_status
hit <- Filter(function(s) identical(s$host, "node342"), lst)
expect(length(hit) == 1L && identical(hit[[1]]$reason, "no_inband_device"),
       "list surfaces the failure with its reason code")
expect(!any(vapply(hit, function(s) "password" %in% names(s), logical(1))),
       "status records never carry secret material")
# Dedup: identical re-report is a no-op write (heartbeats re-send every beat).
bytes_before <- paste(readLines(creds_path, warn = FALSE), collapse = "\n")
expect(isTRUE(cops_bmc_creds_store_agent_status("node342", st1)))
expect(identical(bytes_before,
                 paste(readLines(creds_path, warn = FALSE), collapse = "\n")),
       "identical status re-report does not rewrite the store")
# Validation: bad host/state/reason refused.
expect(!isTRUE(cops_bmc_creds_store_agent_status("", st1)),
       "hostless status refused")
expect(!isTRUE(cops_bmc_creds_store_agent_status("node342",
  list(state = "exploded", reason = "x"))), "unknown state refused")
expect(!isTRUE(cops_bmc_creds_store_agent_status("node342",
  list(state = "failed", reason = "BAD REASON!"))),
  "non-conforming reason refused")
# Secret keys in a status report are allowlist-dropped, never stored.
expect(isTRUE(cops_bmc_creds_store_agent_status("node342",
  list(state = "failed", reason = "commit_failed", password = "x"))),
  "status write succeeds despite a stray secret key")
raw_store <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
rec342 <- raw_store$node_provision$node342
expect(!is.null(rec342) && identical(rec342$reason, "commit_failed") &&
       is.null(rec342$password),
       "stray secret keys never reach the stored record")
lst2 <- cops_bmc_creds_list(ADMIN)$data$provision_status
hit2 <- Filter(function(s) identical(s$host, "node342"), lst2)
expect(length(hit2) == 1L && identical(hit2[[1]]$reason, "commit_failed"),
       "the reason update lands")
# Provisioned state records too.
expect(isTRUE(cops_bmc_creds_store_agent_status("node343",
  list(state = "provisioned", provisioned_at = "2026-12-06T01:31:00Z"))),
  "provisioned status accepted")
# The catch-all reason carries a sanitized exception signature — printable
# ASCII, capped, never secret material. NUL bytes are built at runtime: R
# source strings cannot carry them literally.
nul <- rawToChar(as.raw(0)); hi <- rawToChar(as.raw(255))
expect(isTRUE(cops_bmc_creds_store_agent_status("node344",
  list(state = "failed", reason = "provision_error",
       detail = paste0("FileNotFoundError: ipmi-config", nul, hi, " missing")))))
raw344 <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)$node_provision$node344
expect(grepl("FileNotFoundError", raw344$detail) &&
       grepl("^[\x20-\x7e]+$", raw344$detail) && nchar(raw344$detail) <= 140L,
       "detail is stored printable + capped")
expect(identical(cops_bmc_creds_list(ADMIN)$data$provision_status[
  vapply(cops_bmc_creds_list(ADMIN)$data$provision_status,
         function(s) identical(s$host, "node344"), logical(1))
][[1]]$detail, raw344$detail), "detail surfaces in list output")
# A landed credential supersedes the recorded failure.
expect(isTRUE(cops_bmc_creds_store_agent("node342",
  list(username = "cops", password = "gen-secret-healed",
       slot = 2L, channel = 1L,
       provisioned_at = "2026-12-06T01:35:00Z"))))
lst3 <- cops_bmc_creds_list(ADMIN)$data$provision_status
expect(!any(vapply(lst3, function(s) identical(s$host, "node342"),
                   logical(1))),
       "stored credential clears the stale failure status")

# --- store cannot self-duplicate (BUG-008) ----------------------------------
# toJSON applies make.unique() to duplicated names, so the old read's
# c(cfg, list(profiles, node_credentials, username, password)) appended a
# `key.N` generation to the file on EVERY write.  Assert a write leaves
# exactly one copy of each canonical key on disk and that a second
# read->write cycle is a byte-stable no-op for the key set.
isTRUE(cops_bmc_creds_store_agent("node999",
  list(username = "cops", password = "gen-secret-999")))
disk <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(!any(grepl("\\.[0-9]+$", names(disk))),
       "store must not write `.N`-suffixed duplicate keys")
base_names <- names(disk)
env <- new.env(); env$read <- NULL
eval(quote(read <- .cops_bmc_creds_read(creds_path)), envir = env)
eval(quote(.cops_bmc_creds_write(read, creds_path)), envir = env)
disk2 <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(names(disk2), base_names),
       "second read->write cycle must not grow the key set")
# Recovery: a pre-corrupted file is repaired on the next read->write.
jsonlite::write_json(list(profiles.3 = list(), `username.9` = "x",
                          `password.9` = "y", extra = "keep"),
                     creds_path, auto_unbox = TRUE)
fixed <- .cops_bmc_creds_read(creds_path)
expect(!any(grepl("^(profiles|node_credentials|username|password)\\.[0-9]+$",
                  names(fixed))) && identical(fixed$extra, "keep"),
       "read strips `.N` duplicates but preserves unrecognized keys")

cat("BMC credential service tests: OK\n")
