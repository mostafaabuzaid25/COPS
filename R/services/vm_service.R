# R/services/vm_service.R — VM inventory and control for virtualization
# hosts (pipeline-B `virt_json` host evidence — `kind: host` /
# `hv_active`; profile is never the gate).
#
# VM lifecycle goes through the host agent's provider abstraction
# (libvirt today; other providers later).  Actions are fixed
# operations (vm.start/vm.shutdown/vm.stop/vm.reset) — never arbitrary
# virsh args.  A guest agent can never hard-reset itself; reset only
# exists on a confirmed virtualization host.

#' List VMs on a virtualization host asset.
cops_svc_vm_list <- function(asset_id, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$vm.read)) {
    return(cops_error("forbidden", "Permission denied: vm.read"))
  }
  url <- cops_vm_agent_url(asset_id, "/api/v1/vms")
  if (is.null(url)) return(cops_error("not_found", "no hypervisor route"))
  tls <- cops_agent_tls()
  res <- cops_curl_get_json(url, token = cops_exporter_token(),
                            timeout = 20L, ca = tls$ca,
                            cert = tls$cert, key = tls$key)
  if (!isTRUE(res$ok)) {
    return(cops_error("backend_unreachable",
                      cops_or_dash(res$output, "hypervisor unreachable")))
  }
  list(ok = TRUE, data = res$output)
}

#' Fixed-operation VM control.
cops_svc_vm_action <- function(asset_id, vm_name, operation, actor = "") {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$vm.control)) {
    return(cops_error("forbidden", "Permission denied: vm.control"))
  }
  if (!operation %in% c("start", "shutdown", "stop", "reset")) {
    return(cops_error("invalid_request", "unsupported vm operation"))
  }
  url <- cops_vm_agent_url(asset_id, sprintf(
    "/api/v1/vm/%s/%s", utils::URLencode(vm_name, reserved = TRUE),
    operation))
  if (is.null(url)) return(cops_error("not_found", "no hypervisor route"))
  request_id <- sprintf("vm-%s-%s-%d", operation, vm_name,
                        as.integer(Sys.time()))
  body <- jsonlite::toJSON(list(
    operation = sprintf("vm.%s", operation),
    request_id = request_id,
    issued_at = as.numeric(Sys.time()),
    expires_at = as.numeric(Sys.time()) + 120,
    actor = actor), auto_unbox = TRUE)
  tls <- cops_agent_tls()
  res <- cops_curl_post_json(url, cops_exporter_token(), as.character(body),
                             ca = tls$ca, cert = tls$cert, key = tls$key)
  ok <- isTRUE(res$ok)
  tryCatch(cops_audit_api_action(
    actor, sprintf("%s/%s", asset_id, vm_name),
    sprintf("vm.%s", operation), "/api/v1/vm",
    if (ok) "ok" else "error",
    cops_or_dash(res$output$output %||% res$output, "")),
    error = function(e) NULL)
  if (!ok) {
    return(cops_error("backend_unreachable",
                      cops_or_dash(res$output$message %||% res$output,
                                   "vm action failed")))
  }
  list(ok = TRUE, data = res$output)
}

#' Resolve a virtualization host asset's scheme-aware agent URL.
cops_vm_agent_url <- function(asset_id, path) {
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) {
    res <- cops_resolve_asset(asset_id)
    asset <- res$asset
  }
  if (is.null(asset)) return(NULL)
  cops_agent_url(asset, path)
}

#' Resolve a virtualization host asset's agent route host.
cops_vm_agent_host <- function(asset_id) {
  asset <- cops_registry_get_asset(asset_id)
  if (is.null(asset)) {
    res <- cops_resolve_asset(asset_id)
    asset <- res$asset
  }
  if (is.null(asset)) return(NULL)
  target <- cops_agent_route(asset)
  if (is.null(target)) return(NULL)
  sub(":.*$", "", as.character(target))
}
