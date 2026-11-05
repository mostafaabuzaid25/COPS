# =============================================================================
# api/routes_users.R — User accountability routing.
# Internal dispatch wrappers (cops_route_users_*) + browser REST handlers
# (cops_api_users_*) over the permissioned service layer.
# =============================================================================

.cops_users_status <- function(code) {
  switch(cops_or_dash(code, ""),
    forbidden = 403L, not_found = 404L, invalid_request = 400L,
    suppressed = 200L, not_configured = 503L, 500L)
}

cops_users_respond <- function(res, ctx) {
  if (!isTRUE(res$ok))
    return(cops_api_error(ctx, .cops_users_status(res$error$status),
                          cops_or_dash(res$error$status, "error"),
                          cops_or_dash(res$error$message, "request failed")))
  cops_api_ok(ctx, res$data %||% list())
}

# --- internal dispatch (cops_api_request op=*) -------------------------------

cops_route_users_list <- function(params, actor) {
  cops_svc_users_list(actor, params$search %||% params$q)
}
cops_route_users_get <- function(params, actor) {
  cops_svc_users_get(actor, params$id %||% params$user_id)
}
cops_route_users_sync <- function(params, actor) {
  cops_svc_users_sync(actor, params$username %||% params$user,
                      params$node)
}
cops_route_users_verify_email <- function(params, actor) {
  cops_svc_users_verify_email(actor,
    params$id %||% params$user_id, params$email,
    verified = !identical(params$verified, FALSE))
}
cops_route_users_credit_reset <- function(params, actor) {
  cops_svc_users_credit_reset(actor,
    params$id %||% params$user_id,
    target = suppressWarnings(as.integer(params$target %||% 100)),
    reason = params$reason, ref = params$ref %||% params$ticket)
}
cops_route_incidents_list <- function(params, actor) {
  cops_svc_incidents_list(actor, params$user_id, params$status)
}
cops_route_incidents_from_finding <- function(params, actor) {
  cops_svc_incidents_from_finding(actor, params$finding_id %||% params$id)
}
cops_route_incidents_confirm <- function(params, actor) {
  cops_svc_incident_confirm(actor, params$id %||% params$incident_id,
                            deduction = params$deduction)
}
cops_route_incidents_overturn <- function(params, actor) {
  cops_svc_incident_overturn(actor, params$id %||% params$incident_id,
                             params$reason)
}
cops_route_incidents_resolve <- function(params, actor) {
  cops_svc_incident_resolve(actor, params$id %||% params$incident_id,
                            params$summary %||% params$reason)
}
cops_route_warn_templates <- function(params, actor) {
  cops_svc_warn_templates(actor)
}
cops_route_warn_template_save <- function(params, actor) {
  cops_svc_warn_template_save(actor,
    params$id %||% params$template_id, params$fields %||% params$config %||%
      params[setdiff(names(params), c("id", "template_id"))])
}
cops_route_warn_preview <- function(params, actor) {
  cops_svc_warn_preview(actor, params$user_id, params$template_id,
                        params$incident_id)
}
cops_route_warn_send <- function(params, actor) {
  cops_svc_warn_send(actor, params$user_id, params$template_id,
                     params$incident_id, params$note)
}
cops_route_warn_resend <- function(params, actor) {
  cops_svc_warn_resend(actor, params$notice_id %||% params$id, params$reason)
}
cops_route_warn_deliveries <- function(params, actor) {
  cops_svc_warn_deliveries(actor, params$user_id)
}

# --- browser REST handlers (/api/v1/users*, /api/v1/warnings*) ---------------

cops_api_users_list <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_users_list(actor, params$search %||% params$q),
                     ctx)
}

cops_api_users_get <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_users_get(actor, captures[[1L]]), ctx)
}

cops_api_users_credits <- function(params, actor, ctx, captures) {
  if (!cops_is_permitted(actor, "user.profile.view"))
    return(cops_users_respond(
      cops_error("forbidden", "user.profile.view required"), ctx))
  cops_api_ok(ctx, list(credits = cops_credit_history(captures[[1L]], 200)))
}

cops_api_users_notices <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_warn_deliveries(actor, captures[[1L]]), ctx)
}

cops_api_users_sync <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_users_sync(
    actor, body$username %||% params$username, body$node %||% params$node), ctx)
}

cops_api_users_verify_email <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_users_verify_email(
    actor, captures[[1L]], body$email,
    verified = !identical(body$verified, FALSE)), ctx)
}

cops_api_users_credit_reset <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_users_credit_reset(
    actor, captures[[1L]],
    target = suppressWarnings(as.integer(body$target %||% 100)),
    reason = body$reason, ref = body$ref %||% body$ticket), ctx)
}

cops_api_incidents_list <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_incidents_list(actor, params$user_id,
                                             params$status), ctx)
}

cops_api_incidents_from_finding <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_incidents_from_finding(actor, captures[[1L]]), ctx)
}

cops_api_incidents_confirm <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_incident_confirm(actor, captures[[1L]],
                                               body$deduction), ctx)
}

cops_api_incidents_overturn <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_incident_overturn(actor, captures[[1L]],
                                                body$reason), ctx)
}

cops_api_incidents_resolve <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_incident_resolve(
    actor, captures[[1L]], body$summary %||% body$reason), ctx)
}

cops_api_warn_templates <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_warn_templates(actor), ctx)
}

cops_api_warn_template_save <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  fields <- body$fields %||% body
  cops_users_respond(cops_svc_warn_template_save(actor, captures[[1L]], fields),
                     ctx)
}

cops_api_warn_preview <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_warn_preview(
    actor, body$user_id %||% params$user_id,
    body$template_id %||% params$template_id,
    body$incident_id %||% params$incident_id), ctx)
}

cops_api_warn_send <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_warn_send(
    actor, body$user_id %||% params$user_id,
    body$template_id %||% params$template_id,
    body$incident_id %||% params$incident_id,
    body$note %||% params$note), ctx)
}

cops_api_warn_resend <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_warn_resend(actor, captures[[1L]], body$reason),
                     ctx)
}

cops_api_warn_deliveries <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_warn_deliveries(actor, params$user_id), ctx)
}

# --- Phase 7: reputation/activity/review/appeal/groups/policies -------------

cops_api_users_activity <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_user_activity(actor, captures[[1L]]), ctx)
}

cops_api_users_reputation <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_user_reputation(actor, captures[[1L]]), ctx)
}

cops_api_incidents_review <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_incident_review(
    actor, captures[[1L]], body$action %||% params$action,
    reason = body$reason %||% body$summary,
    deduction = body$deduction,
    impact_class = body$impact_class), ctx)
}

cops_api_incidents_appeal <- function(params, actor, ctx, captures) {
  body <- if (exists("cops_api_body", mode = "function"))
    cops_api_body(ctx$req) else params
  if (inherits(body, "cops_bad_body"))
    return(cops_api_error(ctx, 400L, "invalid_request",
                          "malformed JSON body"))
  cops_users_respond(cops_svc_incident_appeal(
    actor, captures[[1L]], body$reason %||% params$reason), ctx)
}

cops_api_reputation_groups <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_reputation_groups(actor), ctx)
}

cops_api_reputation_policies <- function(params, actor, ctx, captures) {
  cops_users_respond(cops_svc_reputation_policies(actor), ctx)
}
