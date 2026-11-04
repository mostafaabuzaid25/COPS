# =============================================================================
# R/api/routes_workloads.R — thin internal-dispatch layer for the
# workload endpoints.  Capability checks repeat at the service boundary;
# these wrappers only shape params.
# =============================================================================

cops_route_workloads_overview <- function(params, actor) {
  cops_svc_workload_overview(actor)
}

cops_route_workloads_nodes <- function(params, actor) {
  cops_svc_workload_nodes(actor)
}

cops_route_workloads_users <- function(params, actor) {
  cops_svc_workload_users(actor, params)
}

cops_route_workloads_processes <- function(params, actor) {
  cops_svc_workload_processes(actor, params)
}

cops_route_workloads_findings <- function(params, actor) {
  cops_svc_workload_findings(actor, params)
}

cops_route_workloads_finding <- function(params, actor) {
  cops_svc_workload_finding(actor, params$id %||% params$finding_id)
}

cops_route_workloads_trend <- function(params, actor) {
  cops_svc_workload_trend(actor, params$node, params$hours)
}

cops_route_workloads_policies <- function(params, actor) {
  cops_svc_workload_policies(actor)
}

cops_route_workloads_policies_save <- function(params, actor) {
  cfg <- params$config %||% params$policies %||% params
  cops_svc_workload_policies_save(cfg, actor)
}

cops_route_workloads_finding_ack <- function(params, actor) {
  cops_svc_workload_finding_ack(params$id %||% params$finding_id,
                                params$note, actor)
}

cops_route_workloads_finding_suppress <- function(params, actor) {
  cops_svc_workload_finding_suppress(params$id %||% params$finding_id,
                                     params$until, actor)
}

cops_route_workloads_finding_unsuppress <- function(params, actor) {
  cops_svc_workload_finding_unsuppress(params$id %||% params$finding_id,
                                       actor)
}

# --- REST handlers (cops_api_routes()) -------------------------------------
# Translate the service envelope into the HTTP envelope: !ok -> an error
# status derived from the service status string.

.cops_workload_status <- function(code) {
  switch(cops_or_dash(code, ""),
    forbidden = 403L, not_found = 404L, invalid_request = 400L,
    not_configured = 503L, 500L)
}

cops_workload_respond <- function(res, ctx, data_name = NULL) {
  if (!isTRUE(res$ok))
    return(cops_api_error(ctx, .cops_workload_status(res$error$status),
                          cops_or_dash(res$error$status, "error"),
                          cops_or_dash(res$error$message, "request failed")))
  data <- res$data %||% list()
  if (!is.null(data_name)) data <- data[[data_name]]
  cops_api_ok(ctx, data)
}

cops_api_workloads_overview <- function(params, actor, ctx, captures) {
  cops_workload_respond(cops_svc_workload_overview(actor), ctx)
}

cops_api_workloads_nodes <- function(params, actor, ctx, captures) {
  cops_workload_respond(cops_svc_workload_nodes(actor), ctx)
}

cops_api_workloads_users <- function(params, actor, ctx, captures) {
  res <- cops_svc_workload_users(actor, params)
  if (!isTRUE(res$ok)) return(cops_workload_respond(res, ctx))
  cops_api_ok(ctx, list(users = res$data$users,
                        reveal = res$data$reveal),
              page = list(next_cursor = res$data$next_cursor,
                          has_more = isTRUE(res$data$has_more)))
}

cops_api_workloads_processes <- function(params, actor, ctx, captures) {
  res <- cops_svc_workload_processes(actor, params)
  if (!isTRUE(res$ok)) return(cops_workload_respond(res, ctx))
  cops_api_ok(ctx, list(processes = res$data$processes,
                        reveal = res$data$reveal),
              page = list(next_cursor = res$data$next_cursor,
                          has_more = isTRUE(res$data$has_more)))
}

cops_api_workloads_findings <- function(params, actor, ctx, captures) {
  res <- cops_svc_workload_findings(actor, params)
  if (!isTRUE(res$ok)) return(cops_workload_respond(res, ctx))
  cops_api_ok(ctx, list(findings = res$data$findings,
                        reveal = res$data$reveal),
              page = list(next_cursor = res$data$next_cursor,
                          has_more = isTRUE(res$data$has_more)))
}

cops_api_workloads_finding <- function(params, actor, ctx, captures) {
  res <- cops_svc_workload_finding(actor, captures[1L])
  cops_workload_respond(res, ctx)
}

cops_api_workloads_trend <- function(params, actor, ctx, captures) {
  res <- cops_svc_workload_trend(actor, params$node %||% captures[1L],
                                 params$hours)
  cops_workload_respond(res, ctx)
}

cops_api_workloads_policies <- function(params, actor, ctx, captures) {
  cops_workload_respond(cops_svc_workload_policies(actor), ctx)
}

cops_api_workloads_policies_save <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params$body %||% params$config %||% params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          sprintf("malformed JSON body: %s",
                                  body$.__parse_error)))
  cfg <- body$config %||% body$policies %||% body
  cops_workload_respond(cops_svc_workload_policies_save(cfg, actor), ctx)
}

#' POST payload for the finding actions: a JSON body is the REST contract
#' (`{"note": ...}` / `{"until": ...}`); query parameters remain accepted
#' for internal dispatch callers.  Body fields win.  Returns the merged
#' list, or the cops_bad_body marker so the caller answers 400 instead of
#' silently acting without the operator's note/deadline.
.cops_workload_post_params <- function(params, ctx) {
  body <- if (exists("cops_api_body", mode = "function") && !is.null(ctx$req))
    cops_api_body(ctx$req) else list()
  if (inherits(body, "cops_bad_body")) return(body)
  if (!is.list(body)) body <- list()
  utils::modifyList(params %||% list(), body)
}

.cops_workload_bad_body <- function(body, ctx)
  cops_api_error(ctx, 400L, "invalid_request",
                 sprintf("malformed JSON body: %s", body$.__parse_error))

cops_api_workloads_finding_ack <- function(params, actor, ctx, captures) {
  p <- .cops_workload_post_params(params, ctx)
  if (inherits(p, "cops_bad_body")) return(.cops_workload_bad_body(p, ctx))
  res <- cops_svc_workload_finding_ack(captures[1L], p$note, actor)
  cops_workload_respond(res, ctx)
}

cops_api_workloads_finding_suppress <- function(params, actor, ctx, captures) {
  p <- .cops_workload_post_params(params, ctx)
  if (inherits(p, "cops_bad_body")) return(.cops_workload_bad_body(p, ctx))
  res <- cops_svc_workload_finding_suppress(captures[1L], p$until, actor)
  cops_workload_respond(res, ctx)
}

cops_api_workloads_finding_unsuppress <- function(params, actor, ctx, captures) {
  res <- cops_svc_workload_finding_unsuppress(captures[1L], actor)
  cops_workload_respond(res, ctx)
}
