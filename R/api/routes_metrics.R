# R/api/routes_metrics.R — metrics and monitoring routes.

cops_api_metrics <- function(params, actor) {
  node <- cops_validate_node(params$node)
  if (is.null(node)) return(cops_error("invalid_request", "Invalid node name"))
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$metrics.read)) {
    return(cops_error("forbidden", "Permission denied: metrics.read"))
  }
  data <- cops_cache_read_live()
  key <- if (!is.null(data) && is.list(data$nodes)) cops_resolve_node(node, data$nodes) else NULL
  if (is.null(key)) return(cops_error("not_found", "Node not in cache"))
  n <- data$nodes[[key]]
  list(ok = TRUE, data = list(
    cpu = n$cpu,
    memory = n$memory,
    utilization = n$utilization,
    node_telemetry = n$node_telemetry,
    gpu = n$gpu,
    collected_at = n$collected_at
  ), error = NULL)
}

cops_api_monitoring_status <- function(params, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$monitoring.read)) {
    return(cops_error("forbidden", "Permission denied: monitoring.read"))
  }
  host <- as.character(params$host)[1L]
  port <- if (!is.null(params$port)) as.integer(params$port)[1L] else NULL
  token <- as.character(params$token)[1L]
  cops_svc_monitoring_status(host, port = port, token = token)
}

cops_api_monitoring_test <- function(params, actor) {
  if (!cops_is_permitted(actor, COPS_PERMISSIONS$monitoring.read)) {
    return(cops_error("forbidden", "Permission denied: monitoring.read"))
  }
  host <- as.character(params$host)[1L]
  port <- if (!is.null(params$port)) as.integer(params$port)[1L] else NULL
  token <- as.character(params$token)[1L]
  cops_svc_monitoring_test(host, port = port, token = token)
}
