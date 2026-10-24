#!/usr/bin/env Rscript
# tests/test-bmc-creds-observers.R — regression for the row-button observer
# accumulation leak: dynamic per-row/per-asset observeEvent handlers must be
# registered at most once per input id per session.  A raw
# observeEvent(input[[...]], once = FALSE) inside the creds() refresh loop
# re-registers on every list refresh, so one click would fire the action
# N times (duplicate unbind/remove/test side effects).

src <- paste(readLines("R/bmc_creds_ui.R", warn = FALSE), collapse = "\n")

expect <- function(ok, message) {
  if (!isTRUE(ok)) stop(message, call. = FALSE)
}

expect(grepl("reg_button_observer <- function", src, fixed = TRUE),
       "register-once helper must exist in bmc_creds_ui.R")
expect(grepl(".obs_seen", src, fixed = TRUE),
       "session-scoped registration registry must exist")

# Every dynamic row/asset button observer goes through the guard — no raw
# observeEvent(input[[...]] on per-row ids outside the helper itself.
dyn <- gregexpr("observeEvent\\(input\\[\\[", src)[[1]]
expect(length(dyn[dyn > 0]) == 1L,
       "exactly one observeEvent(input[[...]] site allowed — inside reg_button_observer")

expect(grepl('reg_button_observer(paste0("bmc_cred_edit__"', src, fixed = TRUE) &&
       grepl('reg_button_observer(paste0("bmc_cred_rm__"', src, fixed = TRUE) &&
       grepl('reg_button_observer(paste0("bmc_cred_unbind__"', src, fixed = TRUE) &&
       grepl('reg_button_observer(paste0("bmc_cred_test__"', src, fixed = TRUE) &&
       grepl('reg_button_observer(paste0("bmc_cred_test_vnc__"', src, fixed = TRUE),
       "all five dynamic button families must register via the dedup guard")

# Static (non-dynamic-id) observers stay direct — only the per-row loops
# were stacking.  Confirm the refresh loops still re-evaluate the list.
expect(grepl("observeEvent(creds(),", src, fixed = TRUE),
       "the creds() refresh loop must remain for list state")

cat("BMC credential observer dedup tests: OK\n")
