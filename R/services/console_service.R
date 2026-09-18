# R/services/console_service.R — interactive SSH/SOL/BMC-Web/VNC console service.
#
# SSH is used ONLY for interactive console/terminal access initiated by an
# authorized user clicking "Console" or "Terminal".  No persistent session
# exists when the console is closed.

#' Start an SSH console session, gated by console.open permission.
cops_svc_console_start <- function(node, type, actor, auth_session) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$console.open)) {
    cops_audit_api_action(actor, node, "console.open", "api/v1/console", "denied")
    stop("Permission denied: console.open required")
  }
  res <- cops_console_start(node, type = type, actor = actor, auth_session = auth_session)
  cops_audit_console_event(actor, res$target, "start", res$session_id)
  res
}

#' Stop a console session and log its end.
cops_svc_console_stop <- function(session_id, actor) {
  target <- NA_character_
  # Best-effort target extraction from session id: <type>_<node>_s<key>_...
  if (grepl("^(ssh|sol|vnc|kvm|bmc_web|bmc|idrac)_", session_id)) {
    target <- sub("^(ssh|sol|vnc|kvm|bmc_web|bmc|idrac)_", "", session_id)
    target <- sub("_s[0-9a-f]+_.*$", "", target)
  }
  cops_console_stop(session_id)
  cops_audit_console_event(actor, target, "end", session_id)
  list(ok = TRUE, session_id = session_id)
}

#' Paste operator clipboard text into a live VNC console session.
#'
#' Thin service wrapper over cops_console_vnc_paste(): the payload travels
#' only as far as the session's xdotool keystroke injection — it is never
#' journaled, audited (byte count only), or returned to the caller.
cops_svc_console_paste <- function(session_id, text, actor, auth_session) {
  cops_console_vnc_paste(session_id, text, actor = actor,
                         auth_session = auth_session)
}
