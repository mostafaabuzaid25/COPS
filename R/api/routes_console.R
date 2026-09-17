# R/api/routes_console.R — interactive console session routes.

cops_api_console_open <- function(params, actor, session) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  type <- as.character(params$type)[1L]
  # "bmc" is the generic embedded BMC console; "kvm"/"idrac" are deprecated
  # aliases accepted for compatibility.
  if (!type %in% c("ssh", "sol", "bmc", "kvm", "idrac")) {
    return(cops_error("invalid_request", "Invalid console type"))
  }
  res <- tryCatch(
    cops_svc_console_start(node, type, actor, session),
    error = function(e) list(ok = FALSE, output = conditionMessage(e))
  )
  res
}

cops_api_console_close <- function(params, actor) {
  session_id <- as.character(params$session_id)[1L]
  if (!nzchar(session_id)) return(cops_error("invalid_request", "Missing session_id"))
  cops_svc_console_stop(session_id, actor)
}
