#!/usr/bin/env Rscript
# tests/test-bmc-creds-observers.R — regression for the row-button observer
# accumulation leak, adapted to the agent-provisioned credential model.
#
# History: the retired profile-management UI rendered per-row
# edit/remove/unbind/test buttons whose observeEvent(input[[...]]) handlers
# re-registered on every creds() refresh — one click fired N times.  The
# fix deduplicated registration per input id.  Commit 0f8fe442 then
# replaced profile management with the read-only agent-provisioned lane:
# there are no per-row dynamic-id observers at all, only the static
# `input$bmc_cred_verify` probe.
#
# The contract this test now pins: the file must not reintroduce dynamic
# `observeEvent(input[[...]])` sites without a dedup guard — a bare
# dynamically-keyed observeEvent inside a renderUI/reactive loop stacks
# one handler per re-render and duplicates side effects.

src <- paste(readLines("R/bmc_creds_ui.R", warn = FALSE), collapse = "\n")

expect <- function(ok, message) {
  if (!isTRUE(ok)) stop(message, call. = FALSE)
}

# The only legal shapes today: zero dynamic-id observers, or exactly one
# inside a registration-dedup helper (reg_button_observer).  Anything else
# is the stacking leak returning.
dyn <- gregexpr("observeEvent\\(input\\[\\[", src)[[1]]
n_dyn <- length(dyn[dyn > 0])
expect(n_dyn <= 1L,
       "dynamic observeEvent(input[[...]]) sites must be 0, or 1 inside a dedup helper")
if (n_dyn == 1L) {
  expect(grepl("reg_button_observer <- function", src, fixed = TRUE),
         "a dynamic-id observer may only live inside a register-once helper")
  expect(grepl(".obs_seen", src, fixed = TRUE),
         "the register-once helper needs a session-scoped registry")
}

# The static verify probe is the current control surface — pinned so the
# panel keeps its one real action.
expect(grepl("observeEvent(input$bmc_cred_verify", src, fixed = TRUE),
       "the static chassis-verify observer must remain")

# The account/binding lists must stay reactive — either shape keeps the
# refresh contract (legacy creds() loop or the creds_tick-driven reactive).
expect(grepl("observeEvent(creds(),", src, fixed = TRUE) ||
       grepl("creds_tick()", src, fixed = TRUE),
       "the credential list must remain reactive (creds() or creds_tick)")

cat("BMC credential observer dedup tests: OK\n")
