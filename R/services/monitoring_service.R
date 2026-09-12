# R/services/monitoring_service.R — monitoring/telemetry API service layer.
#
# The service layer sits between the COPS Internal API and the monitoring
# integration.  It never runs SSH, pdsh, or installation commands.  It talks
# to the native COPS HTTP exporter on each node or to a configured Prometheus
# /metrics endpoint.

#' Check the monitoring integration status for a host.
#'
#' Returns the same contract as cops_node_exporter_status() but lives in the
# service layer so the UI/REST routes do not call the integration directly.
cops_svc_monitoring_status <- function(host, token = "") {
  cops_node_exporter_status(host, token = token)
}

#' Fetch a full snapshot from a node's exporter.
#'
#' Replaces direct SSH probes for telemetry.  The exporter runs the same shell
# program locally and returns parsed JSON; COPS only makes an HTTP request.
cops_svc_monitoring_snapshot <- function(host, port = NULL, token = "") {
  port <- if (is.null(port)) 3835L else as.integer(port)[1L]
  url <- cops_agent_url_for_host(host, "/api/v1/snapshot", port)
  tls <- cops_agent_tls()
  cops_curl_get_json(url, token = token, timeout = 30L,
                     ca = tls$ca, cert = tls$cert, key = tls$key)
}

#' Test monitoring connectivity for a host.
#'
#' The "Test Connection" button may test API/network connectivity but must
# never install software.
cops_svc_monitoring_test <- function(host, port = NULL, token = "") {
  status <- cops_svc_monitoring_status(host, port = port, token = token)
  list(ok = isTRUE(status$ok),
       status = if (!is.null(status$data)) status$data else list(),
       message = if (isTRUE(status$ok)) "Monitoring API reachable" else status$error$message)
}
