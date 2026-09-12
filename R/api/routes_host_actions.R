# R/api/routes_host_actions.R — graceful host lifecycle routes.

cops_route_host_action_confirm <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "invalid node"))
  action <- as.character(params$action)[1L]
  res <- cops_svc_host_action_confirm(node, action, actor)
  if (!isTRUE(res$allowed)) {
    return(cops_error("policy_denied",
                      cops_or_dash(res$message %||% res$reason, "denied")))
  }
  list(ok = TRUE, data = res)
}

cops_route_host_action <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "invalid node"))
  action <- as.character(params$action)[1L]
  confirm <- params$confirm %||% NULL
  cops_svc_host_action(node, action, confirm = confirm, actor = actor)
}
