# R/api/routes_vm.R — hypervisor VM routes.

cops_route_vm_list <- function(params, actor) {
  asset_id <- as.character(params$asset_id)[1L]
  if (!nzchar(asset_id)) return(cops_error("invalid_request", "asset_id required"))
  cops_svc_vm_list(asset_id, actor)
}

cops_route_vm_action <- function(params, actor) {
  asset_id <- as.character(params$asset_id)[1L]
  vm_name <- as.character(params$vm)[1L]
  operation <- as.character(params$operation %||% params$action)[1L]
  if (!nzchar(asset_id) || !nzchar(vm_name) || !nzchar(operation)) {
    return(cops_error("invalid_request",
                      "asset_id, vm and operation required"))
  }
  cops_svc_vm_action(asset_id, vm_name, operation, actor)
}
