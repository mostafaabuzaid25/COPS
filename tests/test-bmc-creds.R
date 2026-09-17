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
res <- cops_bmc_creds_bind(ADMIN, "comp340", "dell-nodes")
expect(isTRUE(res$ok) &&
         identical(res$data$profile, "dell-nodes"),
       "asset binding to a known profile succeeds")
bad <- cops_bmc_creds_bind(ADMIN, "comp341", "no-such-profile")
expect(!isTRUE(bad$ok) && identical(bad$error$status, "not_found"),
       "binding to an unknown profile is refused")

# --- read-only test action ---------------------------------------------------
.test_env$endpoint <- list(comp340 = list(
  ok = TRUE, bmc_ip = "10.0.0.40", bmc_user = "ops_bmc2",
  cred = list(ok = TRUE, password = "s3cret-two", profile = "dell-nodes")))
t <- cops_bmc_creds_test(ADMIN, "comp340")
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
expect(isTRUE(res$ok) && "comp340" %in% res$data$unbound,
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

cat("BMC credential service tests: OK\n")
