# R/ha_cluster_ui.R — management-cluster view (Proxmox-style).
#
# Read-only surface: every fact comes from cops_ha_status() — the local
# agent's state file plus site.yml.  Peer rows show only what THIS member
# actually observes (reachability via the probe); roles, VIP and edge
# state are asserted only where known — never fabricated.  All mutation
# stays in cops-ha-agent / the cops-ha-* CLIs, deliberately: the UI is a
# status surface, not a control plane.

#' Small labelled pill for cluster state (ok/warn/down/muted/info).
cops_ha_state_pill <- function(text, kind = "neutral") {
  cops_ds_pill(text, kind)
}

#' One-shot formatting: "12s" style heartbeat ages, honest for NULL.
cops_ha_age <- function(secs) {
  s <- if (length(secs)) suppressWarnings(as.numeric(secs)) else NA_real_
  if (length(s) == 0L || is.na(s) || !is.finite(s)) return("unknown")
  if (s < 1) "just now"
  else if (s < 90) sprintf("%ds", round(s))
  else sprintf("%dm %ds", floor(s / 60), round(s %% 60))
}

#' Full cluster body — Config > Cluster tab.
cops_ha_cluster_ui <- function() {
  st <- cops_ha_status()

  # --- HA off / unconfigured: honest empty state, never a fake cluster ----
  if (!isTRUE(st$configured) || !isTRUE(st$enabled)) {
    return(cops_config_workspace(
      "Cluster", "Management-cluster high availability.",
      icon_name = "server",
      cops_config_panel("High availability", icon_name = "server",
        div(class = "cops-banner cops-banner-info",
          shiny::icon("info-circle"),
          if (!isTRUE(st$configured))
            " This deployment is a standalone management node — no ha_members / ha_vip are configured in site.yml."
          else " HA is configured but disarmed (site.yml ha_enabled is false). Arm after cops-ha-bootstrap on every member."),
        if (length(st$prereqs$blockers))
          tags$ul(lapply(st$prereqs$blockers, function(r) tags$li(r))))))
  }

  members <- st$members %||% character(0)
  health  <- st$members_health %||% list()
  n_live  <- sum(vapply(members, function(m) {
    h <- health[[m]]
    isTRUE(h$alive %||% FALSE)
  }, logical(1)))
  self_name <- st$self

  quorum_pill <- if (isTRUE(st$quorum_ok))
    cops_ha_state_pill("quorate", "good")
  else if (identical(st$quorum_ok, FALSE))
    cops_ha_state_pill("quorum lost", "bad")
  else cops_ha_state_pill("quorum unknown", "neutral")

  edge_reported <- length(st$edge$serves) > 0 || length(st$edge$tunnel) > 0
  edge_text <- if (isTRUE(st$edge$tunnel)) "served here (tunnel up)"
    else if (identical(st$role, "active") && edge_reported)
      "VIP held — tunnel down (check cops-hpc-ops-tunnel)"
    else if (length(st$edge$serves))
      "served by the active member"
    else "unknown"

  # --- member rows — one per configured member, probe facts only ---------
  rows <- lapply(seq_along(members), function(i) {
    m <- members[i]
    h <- health[[m]] %||% list()
    is_self <- identical(m, self_name)
    alive <- if (is_self) TRUE else isTRUE(h$alive %||% FALSE)
    role_txt <- if (is_self) cops_or_dash(st$role, "unknown")
      else if (identical(st$role, "active") && alive) "standby"
      else "member"
    vip_txt <- if (is_self && isTRUE(st$owns_vip)) "held"
      else if (is_self) "—"
      else if (identical(st$role, "active")) "—"   # invariant: only active holds it
      else "?"
    edge_txt <- if (is_self) {
      if (isTRUE(st$edge$tunnel)) "serving"
      else if (identical(st$role, "active") && edge_reported) "tunnel down"
      else "—"
    } else if (identical(st$role, "active") && alive) "—"
      else "?"
    beat_txt <- if (is_self) cops_ha_age(st$state_age_s)
      else if (isTRUE(alive)) "probe ok"
      else "unreachable"
    tags$tr(
      tags$td(tagList(m, if (is_self)
        span(class = "cops-pill cops-pill-neutral",
             style = "margin-left:6px", "this node") else NULL)),
      tags$td(sprintf("#%d", i)),
      tags$td(if (alive) cops_ha_state_pill("online", "good")
              else cops_ha_state_pill("unreachable", "bad")),
      tags$td(role_txt),
      tags$td(vip_txt),
      tags$td(edge_txt),
      tags$td(beat_txt))
  })

  member_table <- tags$table(
    class = "table table-condensed cops-aliases-table",
    tags$thead(tags$tr(
      tags$th("Member"), tags$th("Priority"), tags$th("Status"),
      tags$th("Role"), tags$th("VIP"), tags$th("Public edge"),
      tags$th("Heartbeat"))),
    tags$tbody(rows))

  sync_txt <- if (length(st$sync$last_push)) {
    epoch <- suppressWarnings(as.numeric(st$sync$last_push))
    ts <- if (!is.finite(epoch)) "unknown" else tryCatch(format(
      as.POSIXct(epoch, origin = "1970-01-01", tz = "UTC"),
      "%H:%M:%S UTC"), error = function(e) "unknown")
    sprintf("%s push %s", ts,
            if (isTRUE(st$sync$last_push_ok)) "ok" else "failed")
  } else "no push recorded"
  if (isTRUE(st$sync$pending_apply))
    sync_txt <- paste0(sync_txt, " — snapshot staged, applies on promote")

  banner <- if (identical(st$quorum_ok, FALSE))
    div(class = "cops-banner cops-banner-bad",
      shiny::icon("triangle-exclamation"),
      " Quorum lost — the cluster cannot safely promote a member. Check member reachability and ha_probe_port.")
  else if (!isTRUE(st$agent_running))
    div(class = "cops-banner cops-banner-info",
      shiny::icon("triangle-exclamation"),
      " HA agent is not heartbeating on this node — the view below is configuration truth, not live truth. Check cops-ha-agent.service.")

  cops_config_workspace(
    "Cluster",
    sprintf("%d members · %s · VIP %s — status is read-only; failover and fencing run in cops-ha-agent.",
            st$n_members %||% length(members),
            cops_or_dash(st$quorum, "majority"),
            cops_or_dash(st$vip, "—")),
    icon_name = "server",
    badges = tagList(
      quorum_pill,
      cops_ha_state_pill(
        sprintf("%d/%d online", n_live, length(members)),
        if (n_live == length(members)) "good" else "warn")),
    banner,
    cops_config_panel("Members", icon_name = "server", member_table),
    cops_config_panel("This node", icon_name = "circle-info",
      cops_ds_dl(
        cops_ds_kv("Role", cops_or_dash(st$role, "unknown")),
        cops_ds_kv("VIP owned here",
                   if (isTRUE(st$owns_vip)) "yes" else "no"),
        cops_ds_kv("Public edge", edge_text),
        cops_ds_kv("Agent heartbeat", cops_ha_age(st$state_age_s)))),
    cops_config_panel("Replication", icon_name = "rotate",
      cops_ds_dl(
        cops_ds_kv("Last snapshot", sync_txt),
        cops_ds_kv("Witness",
                   if (!isTRUE(st$witness$enabled)) "not configured"
                   else if (isTRUE(st$witness$reachable)) "reachable"
                   else if (identical(st$witness$reachable, FALSE))
                     "unreachable" else "unknown"),
        cops_ds_kv("BMC fencing",
                   if (!isTRUE(st$fence$enabled)) "disabled"
                   else if (isTRUE(st$fence$performed)) "enabled — fired"
                   else "enabled"))),
    p(class = "cops-muted",
      "Peer rows reflect this member's probe view only; cluster operations (bootstrap, demote, resync) are owned by bin/cops-ha-* — never the browser."))
}
