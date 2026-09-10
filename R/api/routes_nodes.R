# R/api/routes_nodes.R — node status and inventory routes.

cops_api_node_status <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$node.read)) {
    return(cops_error("forbidden", "Permission denied: node.read"))
  }
  data <- cops_cache_read_live()
  key <- if (!is.null(data) && is.list(data$nodes)) cops_resolve_node(node, data$nodes) else NULL
  if (is.null(key)) return(cops_error("not_found", "Node not in cache"))
  list(ok = TRUE, data = data$nodes[[key]], error = NULL)
}
