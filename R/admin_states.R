# R/admin_states.R — Phase B loading/error-state kit.
#
# One helper family for every "this surface could not render real content"
# case.  Each state produces consistent markup (`.cops-state cops-state-*`),
# the right ARIA role (status for passive states, alert for error/noperm),
# and actionable copy: what failed / whether data may be stale / what the
# operator can do next.  `retry_input` wires a real Shiny input — pages
# pass the id of their existing refresh observer.
#
# Rules: never fabricate metrics or counts; when the backend failed, say so
# and (optionally) show the raw payload behind a disclosure.

.cops_state_icons <- c(
  loading = "circle-notch", empty = "circle-check", error = "triangle-exclamation",
  stale = "clock", partial = "circle-half-stroke", noperm = "lock")

#' Core state renderer.
#' @param kind    loading | empty | error | stale | partial | noperm
#' @param context short "what this is" — e.g. "Notification overview"
#' @param detail  plain-language explanation + safe next step
#' @param retry_input  Shiny input id for a Retry button (existing observer)
#' @param raw     raw payload/error shown behind a <details> disclosure
cops_state_box <- function(kind = c("loading", "empty", "error", "stale",
                                    "partial", "noperm"),
                           context, detail = NULL, retry_input = NULL,
                           raw = NULL) {
  kind <- match.arg(kind)
  role <- if (kind %in% c("error", "noperm")) "alert" else "status"
  default_detail <- switch(kind,
    loading = "Data is still loading — this usually takes a moment.",
    empty = "Nothing to show here yet.",
    error = "Something went wrong while loading this data. What you see may be incomplete — retry before acting on it.",
    stale = "This data may be out of date. A retry refreshes it.",
    partial = "Some data loaded, but part of it failed — treat missing pieces as unknown, not healthy.",
    noperm = "Your role does not include permission to view this data.")
  div(class = paste("cops-state", paste0("cops-state-", kind)),
      role = role,
      `aria-live` = if (role == "status") "polite" else NULL,
    div(class = "cops-state-icon",
        icon(.cops_state_icons[[kind]]),
        `aria-hidden` = "true"),
    div(class = "cops-state-copy",
      div(class = "cops-state-title", context),
      div(class = "cops-state-detail", detail %||% default_detail),
      if (!is.null(raw) && nzchar(paste(raw, collapse = ""))) {
        tags$details(class = "cops-state-raw",
          tags$summary("Technical details"),
          tags$pre(paste(as.character(raw), collapse = "\n")))
      }),
    if (!is.null(retry_input)) {
      div(class = "cops-state-actions",
        cops_action_button(retry_input, "Retry", icon = icon("rotate-right"),
                     class = "btn btn-sm btn-default"))
    })
}

cops_state_loading <- function(context, detail = NULL, retry_input = NULL)
  cops_state_box("loading", context, detail, retry_input)
cops_state_empty <- function(context, detail = NULL, retry_input = NULL)
  cops_state_box("empty", context, detail, retry_input)
cops_state_error <- function(context, detail = NULL, retry_input = NULL,
                             raw = NULL)
  cops_state_box("error", context, detail, retry_input, raw = raw)
cops_state_stale <- function(context, detail = NULL, retry_input = NULL,
                             raw = NULL)
  cops_state_box("stale", context, detail, retry_input, raw = raw)
cops_state_partial <- function(context, detail = NULL, retry_input = NULL,
                               raw = NULL)
  cops_state_box("partial", context, detail, retry_input, raw = raw)
cops_state_noperm <- function(context, detail = NULL)
  cops_state_box("noperm", context, detail)
