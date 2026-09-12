# R/services/host_action_service.R — graceful OS lifecycle via the agent.
#
# Graceful reboot/shutdown flow:
#   COPS API -> agent POST /api/v1/agent/actions/{reboot,shutdown}
#   -> cops-privd -> systemctl reboot|poweroff
#
# Physical hard reset stays BMC-side (cops_ipmi_power); VM hard reset stays
# hypervisor-side (vm_service).  The power_safety.R contract is preserved:
# fresh evidence + DRAINED + zero jobs + confirmation + actor/evidence
# binding, audited, fail closed.

#' Begin a host-action confirmation (same nonce contract as BMC power).
#'
#' reboot maps to the "reset" confirmation class, shutdown to "off" —
#' equivalent blast radius, same one-shot actor/evidence-bound nonce.
cops_svc_host_action_confirm <- function(node, action, actor = "") {
  cmd <- switch(as.character(action)[1L], reboot = "reset",
                shutdown = "off", NULL)
  if (is.null(cmd)) {
    return(cops_error("invalid_request", "unsupported host action"))
  }
  cops_power_confirmation_create(node, cmd, actor)
}

#' Graceful host action (reboot|shutdown) through the Target Agent.
#'
#' @param confirm  confirmation action object from
#'   cops_svc_host_action_confirm() — required, actor- and evidence-bound,
#'   exactly like BMC power.
cops_svc_host_action <- function(node, action, confirm = NULL, actor = "") {
  action <- as.character(action)[1L]
  perm <- switch(action,
                 reboot = COPS_PERMISSIONS$host.reboot,
                 shutdown = COPS_PERMISSIONS$host.shutdown,
                 NULL)
  if (is.null(perm)) {
    return(cops_error("invalid_request", "unsupported host action"))
  }
  if (!cops_is_permitted(actor, perm)) {
    return(cops_error("forbidden", sprintf("Permission denied: %s", perm)))
  }
  node <- cops_validate_node(node)
  if (is.null(node)) return(cops_error("invalid_request", "invalid node"))

  # Same fail-closed interlock as BMC power: fresh merged evidence,
  # DRAINED state, zero active jobs, one-shot confirmation.
  chk <- cops_power_confirmation_validate(confirm, current_node = node,
                                          actor = actor)
  if (!isTRUE(chk$allowed)) {
    return(cops_error("confirmation_required",
                      cops_or_dash(chk$message %||% chk$reason,
                                   "valid confirmation required")))
  }

  # Resolve the agent route through the Identity Resolver — never a
  # naming-convention transform.
  res <- cops_resolve_asset(node)
  url <- NULL
  if (!is.null(res$asset)) {
    url <- cops_agent_url(res$asset,
                          sprintf("/api/v1/agent/actions/%s", action))
  }
  if (is.null(url)) {
    inv <- cops_identity_inventory_lookup(res$canonical_name %||% node)
    host <- inv$ssh_host %||% inv$high_bw %||% res$canonical_name %||% node
    host <- sub(":.*$", "", as.character(host))
    url <- sprintf("http://%s:%d/api/v1/agent/actions/%s",
                   host, 3835L, action)
  }
  request_id <- sprintf("%s-%s-%d", action, node,
                        as.integer(Sys.time()))
  body <- jsonlite::toJSON(list(
    operation = sprintf("host.%s", action),
    request_id = request_id,
    target = res$asset$agent_id %||% res$canonical_name %||% node,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 120,
    actor = actor), auto_unbox = TRUE)
  tls <- cops_agent_tls(res$asset)
  ans <- cops_curl_post_json(url, cops_exporter_token(), as.character(body),
                             raw = TRUE, ca = tls$ca,
                             cert = tls$cert, key = tls$key)
  ans_data <- ans$output$data %||% list()
  ok <- isTRUE(ans$ok) && isTRUE(ans_data$accepted)
  tryCatch(cops_audit_api_action(
    actor, node, sprintf("host.%s", action),
    sprintf("/api/v1/agent/actions/%s", action),
    if (ok) "ok" else "error",
    cops_or_dash(ans$output$error$message %||% ans$output$message, "")),
    error = function(e) NULL)
  if (!ok) {
    return(cops_error("backend_unreachable",
                      cops_or_dash(ans$output$error$message %||%
                                     ans$output$message,
                                   "agent action failed")))
  }
  list(ok = TRUE, data = list(node = node, action = action,
                              request_id = request_id,
                              state = "DISPATCHED"))
}
