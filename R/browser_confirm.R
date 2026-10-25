# Shared browser confirmation overlay — the ONE user-action confirm surface.
#
# Every destructive/sensitive user action confirms through
# cops_browser_confirm(): a real overlay rendered ABOVE whatever is on the
# page — including the node drawer, which is itself a Shiny modal.
# showModal() can NOT be used here: Shiny owns a single #shiny-modal
# container, so a second showModal would REPLACE the drawer instead of
# stacking over it.  Instead the server sends a "cops_confirm" custom
# message and www/confirm-modal.js builds a dedicated overlay element.
# Inline confirmation cards are prohibited — no cops-confirm-box, nothing
# that reflows the layout.
#
# The overlay is UX ONLY.  Authorization is never delegated to the browser:
# every confirm handler re-checks the authenticated session, capability,
# staged server-side action (pending_action / per-modal staged value), and
# the request nonce.  Each show carries a server-generated request_id; the
# overlay echoes it back inside the confirm payload and handlers validate
# it against the staged nonce — a forged or stale confirm input is a no-op.
#
# Double-submit protection is built in: the overlay is removed the moment
# CONFIRM is clicked so no second click is possible, and server-side the
# staged action is consumed BEFORE dispatch so a replayed event is a no-op.
#
# Usage:
#   cops_browser_confirm(session,
#     title         = "Clear SEL?",
#     message       = "Clear the SEL on node340t?",
#     confirm_label = "Clear SEL",
#     severity      = "danger",
#     details       = list(Node = "node340t", Evidence = "..."),
#     capture       = c("retire_reason", "retire_ack"),  # inputs in `body`
#     confirm_id    = "confirm_action",      # keep existing observers
#     cancel_id     = "cancel_action",
#     request_id    = staged$nonce)
#
# A result is NEVER another confirmation — report via showNotification /
# Jobs / status rows only (spec: results are not confirmations).

#' Server-generated confirmation nonce (hex).  Round-tripped by the
#' overlay payload and validated against the staged action server-side.
cops_confirm_new_nonce <- function() {
  # 64-lower-hex — the same representation cops_power_confirmation_create()
  # uses, because the staged nonce doubles as the power evidence nonce and
  # cops_power_confirmation_validate() requires ^[a-f0-9]{64}$.
  sodium::bin2hex(openssl::rand_bytes(32))
}

#' Show the shared confirmation overlay.
#'
#' @param session       Shiny session (message channel)
#' @param title         header text (plain string)
#' @param message       one-line question / explanation (plain string)
#' @param confirm_label label on the commit button
#' @param cancel_label  label on the abort button
#' @param severity      "info" | "warning" | "danger" — drives the header
#'                      strip and confirm-button tone
#' @param confirm_id    input id for the commit button
#' @param cancel_id     input id for the abort button
#' @param details       named list rendered as key/value rows
#' @param body          extra tag content under the message (inputs, notes) —
#'                      rendered server-side to HTML; inputs inside it are
#'                      read client-side on confirm when listed in `capture`
#' @param capture       element ids inside `body` whose values are captured
#'                      on CONFIRM and sent back as payload$values
#' @param request_id    server nonce echoed back as payload$nonce
#' @return the emitted spec (invisible)
cops_browser_confirm <- function(session,
                                 title,
                                 message = NULL,
                                 confirm_label = "Confirm",
                                 cancel_label = "Cancel",
                                 severity = c("info", "warning", "danger"),
                                 confirm_id = "confirm_action",
                                 cancel_id = "cancel_action",
                                 details = NULL,
                                 body = NULL,
                                 capture = character(0),
                                 request_id = cops_confirm_new_nonce(),
                                 tm_gate = TRUE) {
  severity <- match.arg(severity)
  # Fail closed under Time Machine: every overlay confirm exists to gate a
  # mutation, and mutations are disabled while viewing a historical
  # snapshot.  Callers that ARE the exit path (return-to-live) pass
  # tm_gate = FALSE explicitly.
  if (isTRUE(tm_gate) &&
      isTRUE(tryCatch(cops_cache_time_machine_active(),
                      error = function(e) FALSE))) {
    showNotification(
      "You are viewing a historical snapshot — mutations are disabled. Return to live first.",
      type = "warning", duration = 6)
    return(invisible(NULL))
  }
  spec <- list(
    title = as.character(title),
    message = if (is.null(message)) "" else as.character(message),
    confirm_label = as.character(confirm_label),
    cancel_label = as.character(cancel_label),
    severity = severity,
    confirm_id = confirm_id,
    cancel_id = cancel_id,
    request_id = as.character(request_id),
    details = if (length(details)) details else NULL,
    body = if (is.null(body)) "" else as.character(tagList(body)),
    capture = as.list(as.character(capture)))
  session$sendCustomMessage("cops_confirm", spec)
  invisible(spec)
}

#' Remove the confirmation overlay without emitting a cancel input —
#' used when the staged action was consumed/cleared server-side.
cops_confirm_dismiss <- function(session) {
  session$sendCustomMessage("cops_confirm_dismiss", list())
}

#' Re-enable the overlay buttons after a rejected validation so the
#' operator can correct the inputs and retry without losing them.
cops_confirm_reenable <- function(session) {
  session$sendCustomMessage("cops_confirm_reenable", list())
}

#' Normalize a confirm/cancel payload into list(nonce, values).
cops_confirm_payload <- function(payload) {
  if (is.list(payload))
    return(list(nonce = as.character(payload$nonce %||% ""),
                values = payload$values %||% list()))
  list(nonce = as.character(payload %||% ""), values = list())
}

#' TRUE only when the payload echoes the staged nonce — rejects forged
#' inputs and stale confirmations from an already-dismissed overlay.
cops_confirm_ok <- function(payload, staged_nonce) {
  p <- cops_confirm_payload(payload)
  nzchar(p$nonce) && identical(p$nonce, as.character(staged_nonce %||% ""))
}
