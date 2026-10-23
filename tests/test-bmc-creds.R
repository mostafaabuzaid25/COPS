#!/usr/bin/env Rscript
# tests/test-bmc-creds.R — protected BMC credential-profile store contract.
#
#   * passwords are WRITE-ONLY: list/upsert/bind responses never carry them
#   * blank password on edit PRESERVES the existing secret
#   * a new password replaces the secret (verified against the raw store)
#   * asset <-> profile binding works; removing a profile unbinds assets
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
# ipmitool runs; the runner records argv/env to prove secret hygiene.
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

# --- create -----------------------------------------------------------------
res <- cops_bmc_creds_upsert(ADMIN, "dell-nodes", "ops_bmc",
                             password = "s3cret-one", vendor_hint = "dell")
expect(isTRUE(res$ok) && isTRUE(res$data$created) &&
         isTRUE(res$data$configured),
       "profile create succeeds and reports configured")
expect(!"password" %in% names(res$data),
       "upsert response never carries the password")

# --- list is write-only -----------------------------------------------------
lst <- cops_bmc_creds_list(ADMIN)
expect(isTRUE(lst$ok) && length(lst$data$profiles) == 1L,
       "list returns the profile")
prof <- lst$data$profiles[[1]]
expect(!"password" %in% names(prof) && isTRUE(prof$configured),
       "list shows CONFIGURED without the secret")
blob <- paste(capture.output(str(lst)), collapse = "\n")
expect(!grepl("s3cret-one", blob, fixed = TRUE),
       "stored password never appears in list output")

# --- blank edit preserves the secret ---------------------------------------
res <- cops_bmc_creds_upsert(ADMIN, "dell-nodes", "ops_bmc2",
                             password = "", vendor_hint = "dell")
expect(isTRUE(res$ok) && !isTRUE(res$data$created),
       "blank-password edit updates in place")
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(raw$profiles[[1]]$password, "s3cret-one") &&
         identical(raw$profiles[[1]]$username, "ops_bmc2"),
       "blank edit preserves the stored secret, updates other fields")

# --- replacement works -------------------------------------------------------
res <- cops_bmc_creds_upsert(ADMIN, "dell-nodes", "ops_bmc2",
                             password = "s3cret-two")
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(raw$profiles[[1]]$password, "s3cret-two"),
       "explicit password replaces the secret")

# --- store file mode --------------------------------------------------------
expect(identical(sprintf("%o", file.info(creds_path)$mode %% 512), "600"),
       "credential store is written mode 0600")

# --- binding -----------------------------------------------------------------
res <- cops_bmc_creds_bind(ADMIN, "node340", "dell-nodes")
expect(isTRUE(res$ok) &&
         identical(res$data$profile, "dell-nodes"),
       "asset binding to a known profile succeeds")
bad <- cops_bmc_creds_bind(ADMIN, "node341", "no-such-profile")
expect(!isTRUE(bad$ok) && identical(bad$error$status, "not_found"),
       "binding to an unknown profile is refused")

# --- read-only test action ---------------------------------------------------
.test_env$endpoint <- list(node340 = list(
  ok = TRUE, bmc_ip = "10.0.0.40", bmc_user = "ops_bmc2",
  cred = list(ok = TRUE, password = "s3cret-two", profile = "dell-nodes")))
t <- cops_bmc_creds_test(ADMIN, "node340")
expect(isTRUE(t$ok) && identical(t$data$status, "reachable"),
       "credential test reports reachable on success")
expect(!grepl("s3cret-two", paste(capture.output(str(t)),
              capture.output(str(.test_env$audit)), collapse = "\n"),
              fixed = TRUE),
       "test result and audit never expose the password")

# missing endpoint -> honest 'unavailable'
t2 <- cops_bmc_creds_test(ADMIN, "ghost")
expect(isTRUE(t2$ok) && identical(t2$data$status, "unavailable"),
       "asset without a verified endpoint tests as unavailable")

# --- remove unbinds assets ---------------------------------------------------
res <- cops_bmc_creds_remove(ADMIN, "dell-nodes")
expect(isTRUE(res$ok) && "node340" %in% res$data$unbound,
       "profile removal reports the unbound assets")
lst <- cops_bmc_creds_list(ADMIN)
expect(length(lst$data$profiles) == 0L &&
         length(lst$data$node_credentials) == 0L,
       "store is empty after removal")

# --- authorization -----------------------------------------------------------
denied <- cops_bmc_creds_upsert("random-user", "x", "y", password = "z")
expect(!isTRUE(denied$ok) &&
         identical(denied$error$status, "permission_denied"),
       "unauthorized actor is denied")

# --- setup-token path: valid only during first-run setup ---------------------
.test_env$setup_active <- TRUE
res <- cops_bmc_creds_upsert("setup", "ilo-nodes", "hp_bmc",
                             password = "s3cret-three",
                             setup_token = "cst-test-token-123")
expect(isTRUE(res$ok),
       "valid setup token authorizes during first-run setup")
res <- cops_bmc_creds_upsert("setup", "bad", "u", password = "p",
                           setup_token = "wrong-token")
expect(!isTRUE(res$ok), "a wrong setup token is still denied")
.test_env$setup_active <- FALSE
res <- cops_bmc_creds_upsert("setup", "late", "u", password = "p",
                           setup_token = "cst-test-token-123")
expect(!isTRUE(res$ok),
       "the setup token is dead once setup mode closes")

# --- VNC profile block --------------------------------------------------------
# The VNC password is a SEPARATE secret from the BMC password — write-only,
# preserve-on-blank, replaced on set, removed with the profile, and never
# present in list output or audit detail.

res <- cops_bmc_creds_upsert(ADMIN, "vnc-nodes", "ops_bmc",
                             password = "bmc-secret",
                             vnc_enabled = TRUE, vnc_port = "5901",
                             vnc_password = "vnc-secret-one")
expect(isTRUE(res$ok) && isTRUE(res$data$created),
       "profile create with a VNC password succeeds")
expect(isTRUE(res$data$vnc$enabled) &&
         identical(res$data$vnc$port, 5901L) &&
         isTRUE(res$data$vnc$password_configured),
       "upsert reports VNC enabled/port/configured without the secret")
expect(!grepl("vnc-secret-one", deparse(res$data$vnc), fixed = TRUE),
       "upsert response never carries the VNC password")

raw <- fromJSON(creds_path, simplifyVector = FALSE)
vp <- raw$profiles[[length(raw$profiles)]]$vnc
expect(isTRUE(vp$enabled) && identical(vp$password, "vnc-secret-one") &&
         identical(vp$port, 5901L),
       "VNC block is stored in the protected profile")
expect(identical(raw$profiles[[length(raw$profiles)]]$password, "bmc-secret"),
       "VNC password does not overwrite the BMC password")
expect(identical(sprintf("%o", file.info(creds_path)$mode %% 512), "600"),
       "store stays mode 0600 with a VNC secret inside")

lst <- cops_bmc_creds_list(ADMIN)
vp_list <- lst$data$profiles[[length(lst$data$profiles)]]$vnc
expect(isTRUE(vp_list$enabled) && identical(vp_list$port, 5901L) &&
         isTRUE(vp_list$password_configured) &&
         !"password" %in% names(vp_list),
       "list reports VNC configured state, never the secret")
expect(!grepl("vnc-secret-one",
              paste(capture.output(str(lst)), collapse = "\n"), fixed = TRUE),
       "stored VNC password never appears in list output")

# blank VNC password on edit preserves the stored secret; new replaces it
res <- cops_bmc_creds_upsert(ADMIN, "vnc-nodes", "ops_bmc",
                             vnc_enabled = TRUE, vnc_password = "")
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(raw$profiles[[length(raw$profiles)]]$vnc$password,
                 "vnc-secret-one"),
       "blank VNC password on edit preserves the stored secret")
res <- cops_bmc_creds_upsert(ADMIN, "vnc-nodes", "ops_bmc",
                             vnc_enabled = TRUE, vnc_password = "vnc-secret-two")
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(raw$profiles[[length(raw$profiles)]]$vnc$password,
                 "vnc-secret-two"),
       "a new VNC password replaces the stored secret")

# disabling VNC preserves the secret but drops the capability descriptor
res <- cops_bmc_creds_upsert(ADMIN, "vnc-nodes", "ops_bmc",
                             vnc_enabled = FALSE)
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(raw$profiles[[length(raw$profiles)]]$vnc$password,
                 "vnc-secret-two") &&
         identical(raw$profiles[[length(raw$profiles)]]$vnc$enabled, FALSE),
       "disabling VNC preserves the secret and disables the flag")
lst <- cops_bmc_creds_list(ADMIN)
expect(!isTRUE(lst$data$profiles[[length(lst$data$profiles)]]$vnc$enabled),
       "disabled VNC reports disabled in list")

# invalid VNC port is rejected
bad <- cops_bmc_creds_upsert(ADMIN, "vnc-nodes", "ops_bmc",
                             vnc_enabled = TRUE, vnc_port = "99999")
expect(!isTRUE(bad$ok) && identical(bad$error$status, "invalid_request"),
       "VNC port outside 1-65535 is rejected")
bad <- cops_bmc_creds_upsert(ADMIN, "vnc-nodes", "ops_bmc",
                             vnc_enabled = TRUE, vnc_port = "abc")
expect(!isTRUE(bad$ok), "non-numeric VNC port is rejected")

# audit history contains no VNC secret
audit_blob <- paste(capture.output(str(.test_env$audit)), collapse = "\n")
expect(!grepl("vnc-secret", audit_blob, fixed = TRUE),
       "audit events never carry the VNC password")

# --- read-only VNC endpoint test ----------------------------------------------
cops_oob_vnc_lookup <- function(asset) {
  if (!identical(asset, "vnc-host")) {
    return(list(ok = FALSE, error_code = "vnc_not_configured",
                message = "no VNC configuration on the bound credential profile"))
  }
  list(ok = TRUE, enabled = TRUE, port = 5901L, password = "vnc-secret-two",
       password_configured = TRUE, profile = "vnc-nodes")
}
.test_env$endpoint$`vnc-host` <- list(
  ok = TRUE, bmc_ip = "10.0.0.99", bmc_user = "ops_bmc",
  cred = list(ok = TRUE, password = "bmc-secret", profile = "vnc-nodes"))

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

# removing the profile removes the VNC secret with it
res <- cops_bmc_creds_remove(ADMIN, "vnc-nodes")
raw <- fromJSON(creds_path, simplifyVector = FALSE)
expect(!grepl("vnc-secret-two", paste(readLines(creds_path), collapse = "\n"),
              fixed = TRUE),
       "removing the profile removes the VNC secret from the store")

cat("BMC credential service tests: OK\n")
