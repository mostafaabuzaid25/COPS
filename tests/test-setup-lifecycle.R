#!/usr/bin/env Rscript
# tests/test-setup-lifecycle.R — setup-state lifecycle contract tests.
#
#   * schema round-trips: write -> read -> same fields
#   * legacy {"complete":false} file migrates to UNCONFIGURED on read
#   * token: valid / expired / bounded attempts / locked / burned at READY
#   * forged-guard: mutating paths refuse when unlocked/nonce/token wrong
#   * site write atomicity: rename failure keeps the prior file + errors
#   * SETUP_REQUIRED marker stays derived: exists while != READY, gone at READY
#   * SNMPv3 stores the full field set; missing v3 fields are explicit errors
#   * review reads site.yml values; mgmt IP lands under mgmt_ip (never fnd)
#
# Fixture-only: every path is scoped under a temp dir via env overrides.

`%||%` <- function(x, y) if (is.null(x)) y else x
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
expect <- function(ok, message) {
  if (!isTRUE(ok)) stop(message, call. = FALSE)
  cat("  ok -", message, "\n")
}

base <- getwd()
suppressPackageStartupMessages({
  library(jsonlite); library(openssl); library(sodium); library(yaml)
})

tmp <- tempfile("cops-setup-lc-"); dir.create(tmp)
st_dir <- file.path(tmp, "ops-state"); dir.create(st_dir)
cfg_dir <- file.path(tmp, "config"); dir.create(cfg_dir)
site_yml <- file.path(cfg_dir, "site.yml")

Sys.setenv(
  COPS_SETUP_STATE_FILE = file.path(st_dir, "setup.json"),
  COPS_SITE_CONFIG      = site_yml,
  COPS_SNMP_CREDS_FILE  = file.path(tmp, "snmp_creds.json"),
  COPS_APP_DIR          = base,
  COPS_DEV_INSTANCE     = "1",
  COPS_AUDIT_LOG        = file.path(tmp, "audit.log"))

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "setup_state.R"))
source(file.path(base, "R", "setup_wizard.R"))

cops_audit_log <- function(...) invisible(TRUE)
flag <- cops_setup_flag_file()
SF   <- cops_setup_state_file()

cat("== missing file = installed deployment ==\n")
expect(!isTRUE(cops_setup_required()),
       "missing setup.json does not require setup")
expect(!file.exists(flag),
       "no SETUP_REQUIRED marker on a missing state file")
st <- cops_setup_state()
expect(isTRUE(st$.missing) && identical(st$state, "READY"),
       "missing file reads as READY/.missing sentinel")

cat("== schema round-trip ==\n")
st <- list(state = "UNCONFIGURED",
           setup_token_sha256 = unclass(as.character(
             openssl::sha256(charToRaw("cst-rt")))),
           token_issued_at = "2026-01-01T00:00:00Z",
           token_expires_at = "2099-01-01T00:00:00Z",
           steps = list(welcome = list(site_name = "RT", done = TRUE)))
expect(isTRUE(cops_setup_write(st)), "setup state write succeeds")
rt <- cops_setup_state()
expect(identical(rt$state, "UNCONFIGURED") && identical(rt$version, 1L) &&
         identical(rt$setup_token_sha256, st$setup_token_sha256) &&
         identical(rt$steps$welcome$site_name, "RT") &&
         isTRUE(rt$steps$welcome$done),
       "write -> read -> same state fields")
expect(isTRUE(cops_setup_required()), "UNCONFIGURED requires setup")
expect(file.exists(flag), "SETUP_REQUIRED marker exists while != READY")

cat("== legacy migration on read ==\n")
writeLines(sprintf('{"complete": false, "setup_token_sha256": "%s"}',
                   unclass(as.character(openssl::sha256(charToRaw("cst-legacy"))))), SF)
lg <- cops_setup_state()
expect(identical(lg$state, "UNCONFIGURED") && !isTRUE(lg$complete),
       "legacy {complete:false} migrates to UNCONFIGURED")
raw <- fromJSON(SF, simplifyVector = FALSE)
expect(identical(as.character(raw$state), "UNCONFIGURED") &&
         identical(raw$version, 1L),
       "migrated schema is persisted back to disk")
expect(isTRUE(cops_setup_token_valid("cst-legacy")),
       "legacy token hash still validates after migration")

cat("== token gate: valid / empty / wrong / expired / locked ==\n")
issue <- cops_setup_reopen(actor = "test")
expect(nzchar(issue) && grepl("^cst-", issue),
       "reopen mints a fresh token")
expect(isTRUE(cops_setup_required()),
       "reopen leaves setup required")
expect(file.exists(flag), "reopen recreates SETUP_REQUIRED")
chk <- cops_setup_token_check(issue)
expect(isTRUE(chk$ok) && identical(chk$code, "ok"),
       "fresh token validates")
expect(isTRUE(cops_setup_token_valid(issue)),
       "cops_setup_token_valid signature/behaviour preserved")
bad <- cops_setup_token_check("")
expect(!isTRUE(bad$ok) && identical(bad$code, "mismatch") &&
         identical(cops_setup_state()$token_attempts, 0L),
       "empty token refuses WITHOUT burning an attempt")
wrong <- cops_setup_token_check("cst-nope")
expect(!isTRUE(wrong$ok) && identical(wrong$code, "mismatch") &&
         identical(cops_setup_state()$token_attempts, 1L),
       "wrong token burns exactly one attempt")

# Expiry: hand a state whose expiry is in the past.
st <- cops_setup_state()
st$token_expires_at <- "2000-01-01T00:00:00Z"
cops_setup_write(st)
chk <- cops_setup_token_check(issue)
expect(!isTRUE(chk$ok) && identical(chk$code, "expired") &&
         grepl("reopen", chk$message),
       "expired token refuses with an operator-actionable message")

# Lock: burn attempts to the bound, then even the right token is refused.
issue <- cops_setup_reopen(actor = "test")
for (i in seq_len(COPS_SETUP_TOKEN_MAX_ATTEMPTS)) {
  cops_setup_token_check("cst-guess")
}
st <- cops_setup_state()
expect(isTRUE(st$token_locked) &&
         identical(st$token_attempts, COPS_SETUP_TOKEN_MAX_ATTEMPTS),
       "attempts bound persists token_locked")
chk <- cops_setup_token_check(issue)
expect(!isTRUE(chk$ok) && identical(chk$code, "locked") &&
         grepl("cops-setup reopen", chk$message),
       "locked token refuses even the correct secret")
expect(identical(cops_setup_state()$state, "UNCONFIGURED"),
       "lock keeps state UNCONFIGURED (not RECOVERY_REQUIRED)")

cat("== forged-guard refusals ==\n")
issue <- cops_setup_reopen(actor = "test")   # unlock the token again
expect(!isTRUE(cops_setup_guard(FALSE, "sn-x", "sn-x")),
       "unlocked=FALSE refuses")
expect(!isTRUE(cops_setup_guard(TRUE, "sn-forged", "sn-real")),
       "wrong nonce refuses")
expect(!isTRUE(cops_setup_guard(TRUE, "sn-real", "")),
       "empty expected nonce refuses")
expect(isTRUE(cops_setup_guard(TRUE, "sn-real", "sn-real")),
       "unlocked + bound nonce + setup-required passes")
expect(!isTRUE(cops_setup_guard(TRUE, "sn-real", "sn-real",
                                token = "cst-nope", require_token = TRUE)),
       "require_token refuses a bad token")
expect(isTRUE(cops_setup_guard(TRUE, "sn-real", "sn-real",
                               token = issue, require_token = TRUE)),
       "require_token passes the stored token")

cat("== transitions ==\n")
tr <- cops_setup_transition("ACTIVATING", actor = "test")
expect(!isTRUE(tr$ok), "UNCONFIGURED cannot skip to ACTIVATING")
tr <- cops_setup_transition("CONFIGURING", actor = "test")
expect(isTRUE(tr$ok) && identical(cops_setup_state()$state, "CONFIGURING"),
       "UNCONFIGURED -> CONFIGURING")
tr <- cops_setup_transition("VALIDATING", actor = "test")
expect(isTRUE(tr$ok), "CONFIGURING -> VALIDATING")
tr <- cops_setup_transition("ACTIVATING", actor = "test")
expect(isTRUE(tr$ok), "VALIDATING -> ACTIVATING")
tr <- cops_setup_transition("READY", actor = "test")
expect(isTRUE(tr$ok) && identical(cops_setup_state()$state, "READY"),
       "ACTIVATING -> READY via transition")
tr <- cops_setup_transition("CONFIGURING", actor = "test")
expect(!isTRUE(tr$ok), "READY cannot move back via flow transition")

cat("== READY burns the token + drops the marker ==\n")
issue <- cops_setup_reopen(actor = "test")
expect(isTRUE(cops_setup_complete(actor = "test")),
       "setup complete writes READY")
st <- cops_setup_state()
expect(identical(st$state, "READY") && isTRUE(st$complete) &&
         is.null(st$setup_token_sha256) &&
         nzchar(cops_or_dash(st$completed_at, "")),
       "READY persisted, token hash burned, completion recorded")
expect(!isTRUE(cops_setup_required()), "READY stops requiring setup")
expect(!file.exists(flag), "SETUP_REQUIRED removed at READY")
expect(!isTRUE(cops_setup_token_valid(issue)),
       "burned token no longer validates")

cat("== recovery path ==\n")
issue <- cops_setup_reopen(actor = "test")
expect(isTRUE(cops_setup_recover("helper exploded", actor = "test")),
       "recovery writes RECOVERY_REQUIRED")
st <- cops_setup_state()
expect(identical(st$state, "RECOVERY_REQUIRED") &&
         identical(st$recovery_reason, "helper exploded") &&
         isTRUE(cops_setup_required()) && file.exists(flag),
       "RECOVERY_REQUIRED keeps marker + reason")
tr <- cops_setup_transition("ACTIVATING", actor = "test")
expect(isTRUE(tr$ok), "RECOVERY_REQUIRED -> ACTIVATING retry allowed")

cat("== site write: atomic, locked, cache-refreshing ==\n")
expect(isTRUE(cops_setup_site_write(list(
  site_name = "Lifecycle Site", mgmt = "cops-mgmX",
  mgmt_ip = "10.9.8.7", fnd = "cops.example.org"))$ok),
  "site write merges keys")
y <- read_yaml(site_yml)
expect(identical(y$site_name, "Lifecycle Site") &&
         identical(y$mgmt_ip, "10.9.8.7") && identical(y$mgmt, "cops-mgmX") &&
         identical(y$fnd, "cops.example.org"),
       "mgmt IP persisted under mgmt_ip (frontend under fnd)")
expect(identical(cops_site()$mgmt_ip, "10.9.8.7"),
       "cops_site() cache reload sees the write in-process")
# Simulated rename failure: prior file must remain byte-identical + error.
before <- readChar(site_yml, file.info(site_yml)$size)
real_rename <- file.rename
file.rename <- function(from, to) FALSE
res <- cops_setup_site_write(list(site_name = "SHOULD-NOT-PERSIST"))
file.rename <- real_rename
expect(!isTRUE(res$ok) && grepl("site.yml", res$error$message %||% ""),
       "rename failure surfaces an io error")
expect(identical(readChar(site_yml, file.info(site_yml)$size), before),
       "failed write leaves the prior site.yml untouched")
expect(identical(read_yaml(site_yml)$site_name, "Lifecycle Site"),
       "prior values intact after failed write")

cat("== review reads the real stores ==\n")
cops_bmc_creds_list <- function(actor, setup_token = NULL)
  list(ok = TRUE, data = list(profiles = list()))
cops_load_clusters <- function() list(clusters = list())
cops_read_inventory <- function(...) data.frame(a = 1:3)
rv <- cops_setup_review()
expect(identical(rv$site_name, "Lifecycle Site") &&
         identical(rv$mgmt_ip, "10.9.8.7") &&
         identical(rv$inventory_assets, 3L),
       "review shows persisted site.yml values + real inventory count")

cat("== SNMP credential store ==\n")
# v2c path unchanged: community only.
r <- cops_setup_snmp_save("pdu_ro", "2c", "s3cr3t")
expect(isTRUE(r$ok), "v2c community saves")
creds <- fromJSON(Sys.getenv("COPS_SNMP_CREDS_FILE"),
                  simplifyVector = FALSE)$credentials
expect(identical(creds$pdu_ro$version, "2c") &&
         identical(creds$pdu_ro$community, "s3cr3t") &&
         !nzchar(creds$pdu_ro$auth_passphrase),
       "v2c entry stores community, empty v3 fields")
# v3 full schema.
r <- cops_setup_snmp_save("ups_v3", "3",
                          user = "cops-mon", sec_level = "authPriv",
                          auth_proto = "SHA", auth_passphrase = "auth-secret",
                          priv_proto = "AES", priv_passphrase = "priv-secret")
expect(isTRUE(r$ok), "v3 authPriv saves all fields")
creds <- fromJSON(Sys.getenv("COPS_SNMP_CREDS_FILE"),
                  simplifyVector = FALSE)$credentials
e <- creds$ups_v3
expect(identical(e$version, "3") && identical(e$user, "cops-mon") &&
         identical(e$sec_level, "authPriv") &&
         identical(e$auth_proto, "SHA") &&
         identical(e$auth_passphrase, "auth-secret") &&
         identical(e$priv_proto, "AES") &&
         identical(e$priv_passphrase, "priv-secret") &&
         !nzchar(e$community),
       "v3 entry carries user/sec_level/auth+priv protos+passphrases")
# v3 missing fields are explicit errors, never empty defaults.
r <- cops_setup_snmp_save("bad_v3", "3", user = "u", sec_level = "authPriv",
                          auth_proto = "SHA", auth_passphrase = "a")
expect(!isTRUE(r$ok) && grepl("privacy", res_message <-
         (r$error$message %||% ""), ignore.case = TRUE),
       "authPriv without priv material refuses explicitly")
r <- cops_setup_snmp_save("bad_v3", "3", sec_level = "authNoPriv",
                          auth_proto = "SHA", auth_passphrase = "a")
expect(!isTRUE(r$ok) && grepl("username", r$error$message %||% "",
                              ignore.case = TRUE),
       "v3 without a user refuses explicitly")
# Secret fallback still works for the shared-secret callers.
r <- cops_setup_snmp_save("v3_fb", "3", secret = "shared-secret",
                          user = "u", sec_level = "authNoPriv",
                          auth_proto = "SHA")
expect(isTRUE(r$ok), "v3 authNoPriv accepts shared-secret fallback")

cat("== activation helper contract ==\n")
# Async primitives live in api_client.R (not sourced standalone) — define
# the identical mechanism here so the activation contract is exercised
# against the real detached-job semantics, not a mocked short-circuit.
cops_start_background <- function(command, out, err, pidfile) {
  launch <- sprintf("nohup /bin/bash -c %s > %s 2> %s & echo $! > %s",
                    shQuote(command), shQuote(out), shQuote(err),
                    shQuote(pidfile))
  status <- tryCatch(
    system2("/bin/bash", c("-c", shQuote(launch)), stdout = FALSE,
            stderr = FALSE, wait = TRUE), error = function(e) 1L)
  identical(as.integer(status), 0L) && file.exists(pidfile)
}
cops_sel_async_check <- function(job) {
  if (is.null(job) || !file.exists(job$pidfile)) {
    return(list(running = FALSE, done = FALSE))
  }
  pid <- trimws(tryCatch(readLines(job$pidfile, warn = FALSE),
                         error = function(e) ""))
  running <- file.exists(file.path("/proc", pid))
  elapsed <- as.numeric(difftime(Sys.time(), job$start, units = "secs"))
  if (running && elapsed > job$timeout) {
    try(tools::pskill(pid, 15), silent = TRUE)
    return(list(running = FALSE, done = TRUE, timeout = TRUE,
                out = character(0), err = character(0)))
  }
  if (running) return(list(running = TRUE))
  out <- if (file.exists(job$out)) tryCatch(readLines(job$out, warn = FALSE),
                                            error = function(e) character(0))
         else character(0)
  err <- if (file.exists(job$err)) tryCatch(readLines(job$err, warn = FALSE),
                                            error = function(e) character(0))
         else character(0)
  list(running = FALSE, done = TRUE, timeout = FALSE, out = out, err = err)
}

# Missing helper -> NULL (caller reports honestly, nothing fabricated).
helper <- file.path(tmp, "cops-setup-activate")
Sys.unsetenv("COPS_SETUP_ACTIVATE")
Sys.setenv(COPS_SETUP_ACTIVATE = file.path(tmp, "does-not-exist"))
expect(is.null(cops_setup_activate_start("standalone")),
       "missing activate helper returns NULL")
# Present helper: run it, expect exit capture + output.
writeLines(c("#!/bin/bash", "echo 'step-ok'", "exit 0"), helper)
Sys.chmod(helper, "0755")
Sys.setenv(COPS_SETUP_ACTIVATE = helper)
job <- cops_setup_activate_start("standalone", timeout = 10)
expect(!is.null(job), "helper launches as a detached job")
res <- NULL
for (i in seq_len(40)) {
  res <- cops_setup_activate_parse(job)
  if (isTRUE(res$done)) break
  Sys.sleep(0.25)
}
expect(isTRUE(res$done) && isTRUE(res$ok) && identical(res$exit, 0L) &&
         grepl("step-ok", res$output),
       "activation parse reports exit 0 + step output")
# Non-zero helper -> honest failure.
writeLines(c("#!/bin/bash", "echo 'boom' >&2", "exit 3"), helper)
job <- cops_setup_activate_start("standalone", timeout = 10)
res <- NULL
for (i in seq_len(40)) {
  res <- cops_setup_activate_parse(job)
  if (isTRUE(res$done)) break
  Sys.sleep(0.25)
}
expect(isTRUE(res$done) && !isTRUE(res$ok) && identical(res$exit, 3L),
       "non-zero activation surfaces exit code (never marked READY)")
# Only the standalone role is wired — other roles refuse to launch.
expect(is.null(cops_setup_activate_start("cluster")),
       "non-standalone roles refuse activation launch")

cat("== get-started checklist ==\n")
gfile <- cops_getstarted_file()
expect(basename(gfile) == "get-started.json" &&
         dirname(gfile) == dirname(SF),
       "checklist state lives beside setup.json")
# Deployment is ACTIVATING (not READY) -> card inactive.
expect(!isTRUE(cops_getstarted_active()),
       "checklist hidden before READY")
expect(isTRUE(cops_setup_complete(actor = "test")), "mark READY again")
expect(isTRUE(cops_getstarted_active()),
       "checklist offered after READY when not dismissed")
items <- cops_getstarted_items()
expect(length(items) >= 8L &&
         all(vapply(items, function(i) nzchar(i$label) &&
                      is.logical(i$done), logical(1))),
       "checklist items each carry label + live done flag")
snmp_item <- items[[which(vapply(items, function(i) i$id == "infra",
                                logical(1)))[1L]]]
expect(isTRUE(snmp_item$done),
       "infra item reflects the real SNMP credential store")
ha_item <- items[[which(vapply(items, function(i) i$id == "ha",
                              logical(1)))[1L]]]
expect(!isTRUE(ha_item$done) && nzchar(ha_item$detail),
       "HA item stays pending with real prerequisite reasons")
expect(isTRUE(cops_getstarted_dismiss("test")),
       "dismissal persists")
expect(!isTRUE(cops_getstarted_active()),
       "dismissed checklist stays hidden")
gst <- fromJSON(gfile, simplifyVector = FALSE)
expect(isTRUE(gst$dismissed) && identical(gst$dismissed_by, "test"),
       "dismissal recorded with actor")

cat("\nsetup lifecycle tests: OK\n")
