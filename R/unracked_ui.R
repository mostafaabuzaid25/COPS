# =============================================================================
# R/unracked_ui.R — Unracked Assets table + batch profile toolbar
# =============================================================================
#
# Live registry state only — an unracked row IS the registry asset (agent
# reporting, identity known, no racks.csv placement).  Nothing here creates
# fake CSV rows for display.

#' Profile choices for manual assignment — "auto" clears a manual lock.
COPS_UNRACKED_PROFILE_CHOICES <- c("auto", "cpu", "gpu", "storage",
  "cluster-login", "cluster-head", "management", "vm-guest",
  "hypervisor", "dtn", "compute", "generic")

#' Batch toolbar: selected counter + profile picker + apply button.
#' `ns` prefixes every id; JS delegates clicks/selection inside the
#' `data-batch-scope` container.
cops_unracked_batch_bar <- function(ns_prefix = "") {
  div(class = "cops-unracked-batch",
    tags$label(class = "cops-unracked-selall",
      tags$input(type = "checkbox", class = "cops-unracked-checkall",
                 `data-checkall` = ns_prefix),
      " Select all"),
    span(class = "cops-unracked-count", `data-batch-count` = ns_prefix,
         "Selected: 0"),
    selectInput(paste0(ns_prefix, "batch_profile"), "Profile",
                choices = COPS_UNRACKED_PROFILE_CHOICES,
                selected = "auto", width = "160px"),
    tags$button(type = "button", class = "btn btn-sm btn-primary",
                `data-batch-apply` = ns_prefix,
                icon("sliders-h"), " Apply Profile")
  )
}

#' The Unracked Assets table — one row per live unplaced agent.
#' Columns per spec: checkbox, hostname, BMC IP, agent status, detected
#' profile, effective profile, profile mode, last seen, version, identity
#' state, action (ASSIGN TO RACK).
cops_unracked_table <- function(assets, can_commission = FALSE,
                                can_profile = FALSE, ns_prefix = "") {
  if (is.null(assets) || !is.data.frame(assets) || !nrow(assets)) {
    return(div(class = "cops-asset-empty",
      div(class = "cops-asset-empty-icon", icon("circle-check")),
      tags$strong("No unracked assets"),
      tags$p("Every reporting agent currently has an inventory placement.")))
  }
  rows <- lapply(seq_len(nrow(assets)), function(i) {
    a <- as.list(assets[i, , drop = FALSE])
    aid <- cops_registry_str(a$asset_id)
    host <- cops_or_dash(a$display_name, "unknown")
    bmc <- cops_or_dash(a$bmc, "")
    st_label <- cops_or_dash(a$status, "")
    det <- cops_or_dash(a$detected_profile, "")
    eff <- cops_or_dash(a$profile, "")
    des <- tolower(cops_or_dash(a$desired_profile, ""))
    mode <- toupper(cops_or_dash(a$profile_mode, "auto"))
    istate <- cops_or_dash(a$identity_state, "clear")
    ver <- cops_or_dash(a$agent_version, "")
    seen <- cops_agent_seen_age(a$last_seen)
    conflict <- identical(istate, "conflict")
    tags$tr(class = if (conflict) "needs-attention" else NULL,
      `data-asset` = aid,
      tags$td(class = "cops-unracked-check",
        tags$input(type = "checkbox", class = "cops-unracked-check",
                   `data-profile-check` = aid,
                   disabled = if (!can_profile) "disabled" else NULL)),
      tags$td(class = "cops-asset-identity-cell",
        div(class = "cops-asset-identity",
          span(class = "cops-asset-device-icon", icon("server")),
          div(tags$strong(HTML(cops_cluster_node_link(host))),
              cops_agent_pill(st_label)))),
      tags$td(span(class = "cops-asset-cell is-mono",
                   if (nzchar(bmc)) bmc else "—")),
      tags$td(as.character(cops_ds_pill(
        cops_or_dash(a$state_label %||% st_label, ""),
        cops_agent_state_kind(cops_or_dash(a$state_label %||%
                                           st_label, ""))))),
      tags$td(span(class = "cops-asset-cell is-mono",
                   if (nzchar(det)) det else "—")),
      tags$td(span(class = "cops-asset-cell is-mono",
                   if (nzchar(eff)) eff else "—",
                   # Desired-vs-effective stays visible until the agent
                   # confirms the applied profile (spec: mismatch is not
                   # hidden while a profile job is in flight/failed).
                   if (nzchar(des) && !identical(des, "auto") &&
                       !identical(tolower(eff), des))
                     tags$small(class = "cops-asset-discovered",
                       title = "Desired profile — awaiting agent apply",
                       icon("arrow-right"), " ", toupper(des)))),
      tags$td(as.character(cops_ds_pill(
        mode, if (identical(mode, "AUTO")) "info" else "neutral"))),
      tags$td(span(class = "cops-asset-cell", seen)),
      tags$td(span(class = "cops-asset-cell is-mono",
                   if (nzchar(ver)) ver else "—")),
      tags$td(as.character(cops_ds_pill(
        if (conflict) "Identity Conflict" else "Clear",
        if (conflict) "bad" else "good"))),
      tags$td(class = "cops-asset-row-actions",
        if (can_commission) {
          tags$button(type = "button",
            class = "btn btn-xs btn-success",
            `data-unracked-assign` = aid,
            icon("plus"), " Assign to Rack")
        } else {
          span(class = "cops-muted", "—")
        })
    )
  })
  tagList(
    tags$table(class = "table table-condensed cops-inv-table cops-unracked-table",
      tags$thead(tags$tr(
        tags$th(""),
        tags$th("HOSTNAME"), tags$th("BMC IP"), tags$th("AGENT STATUS"),
        tags$th("DETECTED"), tags$th("EFFECTIVE"), tags$th("MODE"),
        tags$th("LAST SEEN"), tags$th("VERSION"), tags$th("IDENTITY"),
        tags$th("ACTION"))),
      tags$tbody(rows)))
}

#' asset_id -> {hostname, bmc_ip, profile} map for the commission modal's
#' client-side prefill (selection fills the form without a round trip).
unracked_prefill_map <- function(assets) {
  out <- list()
  if (is.null(assets) || !is.data.frame(assets) || !nrow(assets))
    return(out)
  for (i in seq_len(nrow(assets))) {
    a <- as.list(assets[i, , drop = FALSE])
    mode <- tolower(cops_or_dash(a$profile_mode, "auto"))
    prof <- tolower(cops_or_dash(a$desired_profile, ""))
    if (!nzchar(prof)) prof <- tolower(cops_or_dash(a$profile, ""))
    out[[cops_registry_str(a$asset_id)]] <- list(
      hostname = cops_or_dash(a$display_name, ""),
      bmc_ip = cops_or_dash(a$bmc, ""),
      # mode=auto preselects the AUTO choice so accepting the default can
      # never write a manual lock for a merely-detected profile.
      profile = if (identical(mode, "auto")) "auto" else prof,
      profile_mode = mode)
  }
  out
}

#' Dropdown choices for the commission dialog's Unracked Agent picker —
#' "<host> — <bmc> — <PROFILE>" labelled by asset_id.
cops_unracked_choices <- function(assets) {
  if (is.null(assets) || !is.data.frame(assets) || !nrow(assets))
    return(character(0))
  labels <- vapply(seq_len(nrow(assets)), function(i) {
    a <- as.list(assets[i, , drop = FALSE])
    sprintf("%s — %s — %s",
            cops_or_dash(a$display_name, "unknown"),
            cops_or_dash(a$bmc, "no-bmc"),
            toupper(cops_or_dash(a$profile, "auto")))
  }, character(1))
  stats::setNames(as.character(assets$asset_id), labels)
}
