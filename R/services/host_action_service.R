# R/services/host_action_service.R — graceful OS lifecycle via the agent.
#
# Graceful reboot/shutdown flow:
#   COPS API -> agent POST /api/v1/agent/actions/{reboot,shutdown}
#   -> cops-updater -> systemctl reboot|poweroff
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

#' Validate + build a host-action request.  Shared by the synchronous
#' cops_svc_host_action() and the async begin/finish pair used by the Shiny
#' action state machine so the event loop never blocks on the agent POST.
#' Returns a cops_error() or the prepared request list.
cops_svc_host_action_prepare <- function(node, action, confirm = NULL,
                                         actor = "") {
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
  # naming-convention transform.  The cops-updater API (:3837) is primary;
  # the agent action endpoint (:3835) is the fallback for transition
  # nodes that still proxy to the old broker.
  res <- cops_resolve_asset(node)
  url <- url_fallback <- NULL
  if (!is.null(res$asset)) {
    url <- cops_agent_url(res$asset,
                          sprintf("/api/host-%s", action),
                          port = cops_updater_port())
    url_fallback <- cops_agent_url(
      res$asset, sprintf("/api/v1/agent/actions/%s", action))
  }
  if (is.null(url)) {
    # No enrolled agent identity -> fail closed.  Never synthesize a
    # plaintext route from ssh_host/inventory fields.
    return(cops_error("identity_unresolved",
                      sprintf("no enrolled agent identity for %s", node)))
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
  list(node = node, action = action, request_id = request_id,
       url = url, url_fallback = url_fallback,
       body = as.character(body), tls = tls)
}

#' Shared completion for the host action: decode the {ok,data} envelope,
#' audit, and normalize to the service result shape.
cops_svc_host_action_result <- function(prep, parsed_ok, data,
                                        error_message = "") {
  ans_data <- data %||% list()
  ok <- isTRUE(parsed_ok) && isTRUE(ans_data$accepted)
  tryCatch(cops_audit_api_action(
    prep$actor, prep$node, sprintf("host.%s", prep$action),
    sprintf("/api/v1/agent/actions/%s", prep$action),
    if (ok) "ok" else "error",
    cops_or_dash(error_message, "")), error = function(e) NULL)
  if (!ok) {
    return(cops_error("backend_unreachable",
                      cops_or_dash(error_message, "agent action failed")))
  }
  list(ok = TRUE, data = list(node = prep$node, action = prep$action,
                              request_id = prep$request_id,
                              state = "DISPATCHED"))
}

#' Dispatch ``agent.uninstall`` to a node's cops-updater
#' (/api/agent/uninstall -> detached transient unit that stops the agent
#' units, removes the wheels, credentials, identity and runtime state).
#'
#' This is the "remove like remote update" lifecycle op: same mTLS +
#' request_id dispatch path, same management-identity-only node gate.
#' The node cannot report completion — it deletes itself — so a DISPATCHED
#' result plus the heartbeat going silent is the completion evidence.
#' Server-side the asset row stays; its agent state goes stale, which is
#' the honest post-removal representation.
cops_svc_agent_uninstall <- function(node, actor = "") {
  if (!cops_is_permitted(actor, "agent:manage")) {
    return(cops_error("forbidden", "Permission denied: agent:manage"))
  }
  node <- cops_validate_node(node)
  if (is.null(node)) return(cops_error("invalid_request", "invalid node"))
  res <- cops_resolve_asset(node)
  url <- url_fallback <- NULL
  if (!is.null(res$asset)) {
    url <- cops_agent_url(res$asset, "/api/agent/uninstall",
                          port = cops_updater_port())
    url_fallback <- cops_agent_url(
      res$asset, "/api/v1/agent/actions/uninstall")
  }
  if (is.null(url)) {
    return(cops_error("identity_unresolved",
                      sprintf("no enrolled agent identity for %s", node)))
  }
  request_id <- sprintf("uninstall-%s-%d", node, as.integer(Sys.time()))
  body <- jsonlite::toJSON(list(
    operation = "agent.uninstall",
    request_id = request_id,
    target = res$asset$agent_id %||% res$canonical_name %||% node,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 120,
    actor = actor), auto_unbox = TRUE)
  tls <- cops_agent_tls(res$asset)
  ans <- cops_curl_post_json(url, cops_exporter_token(),
                             as.character(body), raw = TRUE,
                             ca = tls$ca, cert = tls$cert, key = tls$key)
  # Transition fallback — nothing answered on the updater port; the node
  # still runs the agent-proxied broker path.
  if (!isTRUE(ans$ok) && !is.list(ans$output) &&
      !is.null(url_fallback)) {
    ans <- cops_curl_post_json(url_fallback, cops_exporter_token(),
                               as.character(body), raw = TRUE,
                               ca = tls$ca, cert = tls$cert, key = tls$key)
  }
  ans_data <- if (is.list(ans$output)) ans$output$data %||% list() else list()
  ok <- isTRUE(ans$ok) && isTRUE(ans_data$accepted)
  msg <- if (is.list(ans$output)) {
    cops_or_dash(ans$output$error$message %||% ans$output$message, "")
  } else cops_or_dash(ans$output, "")
  tryCatch(cops_audit_api_action(
    actor, node, "agent.uninstall", "/api/agent/uninstall",
    if (ok) "ok" else "error", cops_or_dash(msg, "")),
    error = function(e) NULL)
  if (!ok) {
    return(cops_error("backend_unreachable",
                      cops_or_dash(msg, "agent uninstall dispatch failed")))
  }
  list(ok = TRUE, data = list(node = node, request_id = request_id,
                              state = "DISPATCHED"))
}

#' Graceful host action (reboot|shutdown) through the Target Agent.
#'
#' @param confirm  confirmation action object from
#'   cops_svc_host_action_confirm() — required, actor- and evidence-bound,
#'   exactly like BMC power.
cops_svc_host_action <- function(node, action, confirm = NULL, actor = "") {
  prep <- cops_svc_host_action_prepare(node, action, confirm, actor)
  if (is.null(prep$url)) return(prep)    # cops_error() result
  ans <- cops_curl_post_json(prep$url, cops_exporter_token(), prep$body,
                             raw = TRUE, ca = prep$tls$ca,
                             cert = prep$tls$cert, key = prep$tls$key)
  # Transition fallback: nothing answered on the updater port — the node
  # still runs the agent-proxied broker path.
  if (!isTRUE(ans$ok) && !is.list(ans$output) &&
      !is.null(prep$url_fallback)) {
    ans <- cops_curl_post_json(prep$url_fallback, cops_exporter_token(),
                               prep$body, raw = TRUE, ca = prep$tls$ca,
                               cert = prep$tls$cert, key = prep$tls$key)
  }
  prep$actor <- actor
  ans_data <- if (is.list(ans$output)) ans$output$data %||% list() else list()
  msg <- if (is.list(ans$output)) {
    cops_or_dash(ans$output$error$message %||% ans$output$message, "")
  } else cops_or_dash(ans$output, "")
  cops_svc_host_action_result(prep, isTRUE(ans$ok), ans_data, msg)
}

#' Async variant for the Shiny action state machine.  `_begin` performs the
#' permission/confirmation gate and launches the agent POST in the
#' background; `_finish` decodes the reply (NULL while still running).
cops_svc_host_action_begin <- function(node, action, confirm = NULL,
                                       actor = "") {
  prep <- cops_svc_host_action_prepare(node, action, confirm, actor)
  if (is.null(prep$url)) return(prep)    # cops_error() result
  prep$actor <- actor
  job <- cops_http_async_start(prep$url, "POST", body = prep$body,
                               token = cops_exporter_token(), timeout = 20L,
                               ca = prep$tls$ca, cert = prep$tls$cert,
                               key = prep$tls$key, tag = "host-action")
  if (is.null(job)) {
    return(cops_error("backend_unreachable",
                      "failed to launch agent request"))
  }
  prep$job <- job
  prep
}

cops_svc_host_action_finish <- function(begun) {
  res <- cops_http_async_parse(NULL, begun$job, mode = "data")
  if (is.null(res)) return(NULL)
  # Transition fallback: the updater port did not answer — retry once
  # synchronously against the agent action endpoint.
  if (!isTRUE(res$ok) && !is.list(res$output) &&
      !is.null(begun$url_fallback)) {
    ans <- cops_curl_post_json(begun$url_fallback, cops_exporter_token(),
                               begun$body, raw = TRUE, ca = begun$tls$ca,
                               cert = begun$tls$cert, key = begun$tls$key)
    ans_data <- if (is.list(ans$output)) {
      ans$output$data %||% list()
    } else list()
    msg <- if (is.list(ans$output)) {
      cops_or_dash(ans$output$error$message %||% ans$output$message, "")
    } else cops_or_dash(ans$output, "")
    return(cops_svc_host_action_result(begun, isTRUE(ans$ok),
                                       ans_data, msg))
  }
  if (isTRUE(res$ok)) {
    data <- res$output %||% list()
    msg <- cops_or_dash(data$message, "")
  } else {
    data <- list()
    msg <- cops_or_dash(res$output, "")
  }
  cops_svc_host_action_result(begun, isTRUE(res$ok), data, msg)
}
