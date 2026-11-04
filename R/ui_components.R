# COPS Design System — reusable UI components
# Used by the node drawer and other surfaces for a consistent production UI.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
cops_short_status <- function(status, max_len = 20) {
  if (is.null(status) || !nzchar(as.character(status))) return("\u2014")
  s <- tolower(as.character(status))
  label <- switch(s,
    "reachable" = "SSH ACTIVE",
    "authentication_failed" = "AUTH FAILED",
    "host_key_error" = "HOST KEY",
    "timeout" = "SSH TIMEOUT",
    "connection_refused" = "SSH REFUSED",
    "network_unreachable" = "NET UNREACHABLE",
    "dns_failure" = "DNS FAIL",
    "service_error" = "SSH SERVICE ERROR",
    "unreachable" = "UNREACHABLE",
    "not_attempted_powered_off" = "POWERED OFF",
    "not_attempted_power_unknown" = "BMC POWER UNKNOWN",
    toupper(gsub("_", " ", as.character(status))))
  if (nchar(label) > max_len) return(paste0(substring(label, 1, max_len - 1), "\u2026"))
  label
}

cops_ds_na <- function(x, na = "\u2014") {
  if (is.null(x) || length(x) == 0 || all(is.na(x)) || all(as.character(x) == ""))
    return(na)
  if (is.list(x) && length(x) == 1) x <- x[[1]]
  if (is.numeric(x) && length(x) == 1) return(as.character(x))
  as.character(x)[1]
}

cops_ds_default <- function(x, default = "\u2014") cops_ds_na(x, default)

cops_ds_state_kind <- function(state) {
  if (is.null(state) || !nzchar(as.character(state))) return("unknown")
  s <- tolower(as.character(state))
  if (s %in% c("collected", "done", "completed", "ok", "healthy", "reachable",
               "on", "idle", "up", "ssh active")) return("good")
  if (s %in% c("warning", "degraded", "mixed", "warn", "drain", "draining",
               "drained", "planned", "reserved")) return("warn")
  if (s %in% c("failed", "bad", "critical", "unhealthy", "unreachable",
               "down", "off", "dead")) return("bad")
  if (s %in% c("missing", "unknown", "not collected", "na")) return("unknown")
  if (s %in% c("not_attempted_power_unknown")) return("unknown")
  if (s %in% c("not_attempted_powered_off")) return("off")
  if (s %in% c("authentication_failed", "host_key_error", "timeout",
               "connection_refused", "network_unreachable", "dns_failure",
               "service_error")) return("warn")
  "neutral"
}

#' Action button that participates in the client-side busy convention.
#'
#' Marks the control with `data-cops-busy="action"` so www/action-busy.js
#' can give immediate feedback without maintaining a per-button id list —
#' any new action button opts in simply by using this helper.  Server-side
#' busy state (cops_set_busy) remains authoritative; the JS affordance only
#' covers the click -> server round-trip gap and is released by the
#' server-driven re-render.
#'
#' Lives here (not in node_ui.R) so every UI surface — and every
#' lightweight unit fixture — can build buttons without sourcing the
#' node drawer.
cops_action_button <- function(inputId, label, icon = NULL,
                               class = "btn btn-sm btn-default",
                               disabled = FALSE, ...) {
  btn <- actionButton(inputId, label, icon = icon,
                      class = paste(class, "cops-action"),
                      disabled = disabled, ...)
  tagAppendAttributes(btn, `data-cops-busy` = "action")
}

# ---------------------------------------------------------------------------
# Cards and sections
# ---------------------------------------------------------------------------
cops_ds_card <- function(title = NULL, ..., class = NULL, compact = FALSE,
                         stamp = NULL) {
  body_class <- "cops-ds-card-body"
  if (isTRUE(compact)) body_class <- paste(body_class, "compact")
  # `stamp` rides the header line as a SIBLING of .cops-ds-card-header —
  # the header's text stays exactly the title so cards remain addressable
  # by name while provenance still shows on the same visual row.
  header <- if (!is.null(title) || !is.null(stamp)) {
    if (is.null(stamp))
      div(class = "cops-ds-card-header", title)
    else
      div(class = "cops-ds-card-head",
          div(class = "cops-ds-card-header", title),
          stamp)
  }
  tagList(
    div(class = paste("cops-ds-card", class), header,
        div(class = body_class, ...))
  )
}

cops_ds_section <- function(title, ..., class = NULL) cops_ds_card(title = title, ..., class = class)

cops_ds_grid <- function(..., cols = 2, class = NULL) {
  cls <- paste0("cops-ds-grid-", as.integer(cols))
  if (!is.null(class)) cls <- paste(cls, class)
  div(class = cls, ...)
}

# ---------------------------------------------------------------------------
# Key / value rows
# ---------------------------------------------------------------------------
cops_ds_kv <- function(label, value, class = NULL, wide = FALSE) {
  if (inherits(value, "shiny.tag") || inherits(value, "shiny.tag.list")) {
    v <- value
  } else if (is.null(value) || length(value) == 0 || all(is.na(value))) {
    v <- span(class = "cops-ds-na", "\u2014")
  } else if (is.numeric(value)) {
    v <- span(class = "cops-ds-value-mono", as.character(value))
  } else {
    v <- span(as.character(value))
  }
  dt_class <- "cops-ds-dt"
  if (isTRUE(wide)) dt_class <- paste(dt_class, "cops-ds-dt-wide")
  div(class = paste("cops-ds-dl-row", class),
    div(class = dt_class, label),
    div(class = "cops-ds-dd", v)
  )
}

cops_ds_dl <- function(..., class = NULL) {
  div(class = paste("cops-ds-dl", class), ...)
}

# ---------------------------------------------------------------------------
# Badges and pills
# ---------------------------------------------------------------------------
cops_ds_pill <- function(text, kind = "neutral", color = NULL, icon = NULL) {
  cls <- paste("cops-ds-pill", kind)
  if (!is.null(color) && nzchar(color)) {
    style <- sprintf("background:%s20;border-color:%s50;color:%s;", color, color, color)
    return(span(class = cls, style = style, if (!is.null(icon)) tagList(shiny::icon(icon), text) else text))
  }
  span(class = cls, if (!is.null(icon)) tagList(shiny::icon(icon), text) else text)
}

cops_ds_pill_state <- function(state, text = NULL) {
  if (is.null(text) && is.null(state)) return(cops_ds_pill("\u2014", "unknown"))
  if (is.null(text)) text <- toupper(as.character(state))
  cops_ds_pill(text, cops_ds_state_kind(as.character(state)))
}

# ---------------------------------------------------------------------------
# KPIs
# ---------------------------------------------------------------------------
cops_ds_kpi <- function(label, value, note = NULL, kind = "neutral") {
  div(class = paste("cops-ds-kpi", kind),
    div(class = "cops-ds-kpi-label", label),
    div(class = "cops-ds-kpi-value", cops_ds_na(value, "\u2014")),
    if (!is.null(note)) div(class = "cops-ds-kpi-note", note) else NULL
  )
}

cops_ds_kpi_grid <- function(...) div(class = "cops-ds-kpi-grid", ...)

# ---------------------------------------------------------------------------
# Progress
# ---------------------------------------------------------------------------
cops_ds_progress <- function(value, max_value = 100, unit = "percent", kind = "good",
                            digits = 1, label = NULL, cap = NULL, mode = NULL) {
  v <- suppressWarnings(as.numeric(value))
  if (length(v) == 0 || is.na(v) || !is.finite(v)) {
    return(span(class = "cops-ds-na", "not collected"))
  }
  m <- suppressWarnings(as.numeric(max_value))
  if (is.na(m) || m <= 0) m <- 100
  pct <- min(100, max(0, 100 * v / m))
  # Visual floor only: keep the bar from vanishing on tiny non-zero
  # measurements without altering the reported value.
  bar_pct <- if (pct < 5 && v > 0) 5 else pct
  if (unit == "percent") {
    display <- sprintf(paste0("%.", digits, "f%%"), pct)
  } else if (unit == "W") {
    display <- sprintf("%.0f W", v)
  } else if (unit == "C") {
    display <- sprintf("%.0f \u00b0C", v)
  } else if (unit == "GB") {
    display <- sprintf("%.1f GB", v)
  } else {
    display <- as.character(round(v, digits))
  }
  if (is.null(label)) label <- display
  if (is.null(cap)) {
    cap <- if (unit == "percent") "OF 100%" else paste("/", round(m, 1), unit)
  }
  fill <- cops_progress_fill_style(pct / 100)
  div(class = paste("cops-ds-progress", kind),
    div(class = "cops-ds-progress-bar",
        style = sprintf("width:%.2f%%; %s", bar_pct, fill)),
    div(class = "cops-ds-progress-text",
        span(class = "cops-ds-progress-label", label),
        span(class = "cops-ds-progress-cap", cap))
  )
}

# ---------------------------------------------------------------------------
# Empty / alert
# ---------------------------------------------------------------------------
cops_ds_empty <- function(text) div(class = "cops-ds-empty cops-empty", text)
cops_ds_alert <- function(text, kind = "warn") div(class = paste("cops-ds-alert", kind), text)

# ---------------------------------------------------------------------------
# Uptime / age helpers
# ---------------------------------------------------------------------------
cops_ds_uptime <- function(seconds) {
  if (is.null(seconds) || is.na(seconds)) return("\u2014")
  s <- as.numeric(seconds)
  if (s < 60) return(sprintf("%ds", s))
  if (s < 3600) return(sprintf("%dm", round(s/60)))
  if (s < 86400) return(sprintf("%dh %dm", floor(s/3600), floor((s%%3600)/60)))
  d <- floor(s/86400)
  if (d < 365) return(sprintf("%dd %dh", d, floor((s%%86400)/3600)))
  sprintf("%dy %dd", floor(d/365), d%%365)
}

# ---------------------------------------------------------------------------
# Title / flex utilities
# ---------------------------------------------------------------------------
cops_ds_section_title <- function(title) div(class = "cops-ds-section-title", title)
cops_ds_flex <- function(...) div(class = "cops-ds-flex-row", ...)
cops_ds_stack <- function(..., gap = "md") div(class = paste0("cops-ds-stack-", gap), ...)

# ---------------------------------------------------------------------------
# Shell primitives — menus, disclosures, page headers, toolbars, summaries
# ---------------------------------------------------------------------------

#' Accessible disclosure menu built on <details>/<summary>.
#'
#' The summary is the trigger (a real focusable element — Enter/Space toggle
#' natively); `...` are the menu items: ordinary Shiny action/download
#' buttons keep their input IDs and busy contract, so the server side is
#' untouched when a control moves from a button row into a menu.
#' www/shell.js closes open menus on outside click / Escape / item
#' activation and handles arrow-key roving focus.  `align = "end"` anchors
#' the list to the trigger's right edge.
cops_menu <- function(label, ..., id = NULL, icon = NULL, class = NULL,
                      trigger_class = "cops-ds-btn cops-ds-btn-outline",
                      align = "end", title = NULL, menu_label = NULL,
                      dismiss_items = TRUE, width = NULL) {
  items <- list(...)
  det <- tags$details(id = id,
    class = paste("cops-menu", class, paste0("is-align-", align)),
    tags$summary(class = paste("cops-menu-trigger", trigger_class),
                 role = "button", `aria-haspopup` = "menu", title = title,
                 if (!is.null(icon)) icon else NULL,
                 span(class = "cops-menu-trigger-label", label),
                 shiny::icon("chevron-down", class = "cops-menu-caret")),
    div(class = "cops-menu-list", role = "menu",
        `aria-label` = menu_label %||% label,
        style = if (!is.null(width)) sprintf("min-width:%s;", width) else NULL,
        items))
  if (!isTRUE(dismiss_items))
    det <- tagAppendAttributes(det, `data-cops-keep` = "1")
  det
}

#' Collapsed supporting detail — one shared <details> shape for secondary
#' metrics, connection details and technical identifiers.
cops_disclosure <- function(summary, ..., class = NULL, open = FALSE,
                            id = NULL, count = NULL) {
  tag <- tags$details(id = id, class = paste("cops-disclosure", class),
    tags$summary(class = "cops-disclosure-summary",
                 shiny::icon("chevron-right", class = "cops-disclosure-caret"),
                 span(class = "cops-disclosure-title", summary),
                 if (!is.null(count)) span(class = "cops-disclosure-count", count) else NULL),
    div(class = "cops-disclosure-body", ...))
  if (isTRUE(open)) tag <- tagAppendAttributes(tag, open = "open")
  tag
}

#' Compact page header: one title line, a short description, optional
#' meta badges and a right-aligned action cluster.  Replaces the tall
#' gradient hero on operational workspaces; `cops_config_workspace()` keeps
#' the hero for the administration shell.
cops_page_header <- function(title, description = NULL, eyebrow = NULL,
                             icon_name = NULL, meta = NULL, actions = NULL,
                             class = NULL, level = 2) {
  heading <- if (identical(level, 3)) tags$h3 else tags$h2
  div(class = paste("cops-page-header", class),
    div(class = "cops-page-header-copy",
      if (!is.null(icon_name)) div(class = "cops-page-header-icon", shiny::icon(icon_name)) else NULL,
      div(class = "cops-page-header-text",
        if (!is.null(eyebrow)) div(class = "cops-page-eyebrow", eyebrow) else NULL,
        heading(class = "cops-page-title", title),
        if (!is.null(description)) tags$p(class = "cops-page-description", description) else NULL)),
    if (!is.null(meta) || !is.null(actions))
      div(class = "cops-page-header-side",
        if (!is.null(meta)) div(class = "cops-page-header-meta", meta) else NULL,
        if (!is.null(actions)) div(class = "cops-page-header-actions", actions) else NULL)
    else NULL)
}

#' Operational toolbar: groups of labelled controls on one wrapping row.
#' Uses the existing .cops-ds-toolbar density; `bordered = FALSE` drops the
#' surface/border so it can sit directly under a page header.
cops_toolbar <- function(..., class = NULL, label = "Toolbar",
                         bordered = TRUE) {
  div(class = paste("cops-ds-toolbar", if (!isTRUE(bordered)) "cops-toolbar-flush" else NULL,
                    class),
      role = "toolbar", `aria-label` = label, ...)
}

cops_toolbar_group <- function(..., label = NULL, class = NULL, grow = FALSE,
                               `for` = NULL) {
  div(class = paste("cops-ds-toolbar-group", class,
                    if (isTRUE(grow)) "is-grow" else NULL),
    if (!is.null(label))
      tags$label(class = "cops-toolbar-label", `for` = `for`, label) else NULL,
    ...)
}

cops_toolbar_spacer <- function() div(class = "cops-ds-toolbar-spacer")

#' Compact summary row (≈ four cards).  Each `cops_ds_kpi()` child keeps
#' the label / value / note contract; the strip only sets density.
cops_summary_strip <- function(..., class = NULL, id = NULL) {
  div(id = id, class = paste("cops-summary-strip", class), ...)
}

#' Honest data-state vocabulary shared by node, PDU and collection
#' surfaces.  Every state carries a distinct label, tone and meaning so
#' "no reading" is never rendered like a measured zero or a confirmed
#' "none".  Returns a pill; `text` overrides the default label.
COPS_DATA_STATES <- list(
  not_configured   = list(label = "Not configured",      kind = "muted"),
  awaiting         = list(label = "Awaiting first reading", kind = "neutral"),
  unsupported      = list(label = "Not reported",        kind = "muted"),
  healthy          = list(label = "Healthy",             kind = "good"),
  degraded         = list(label = "Degraded",            kind = "warn"),
  stale            = list(label = "Stale",               kind = "warn"),
  unreachable      = list(label = "Unreachable",         kind = "bad"),
  permission_denied = list(label = "Permission denied",  kind = "warn"),
  collection_failed = list(label = "Collection failed",  kind = "bad"),
  breach           = list(label = "Threshold exceeded",  kind = "bad"),
  zero             = list(label = "Measured 0",          kind = "neutral"),
  unknown          = list(label = "Unknown",             kind = "unknown")
)

cops_data_state <- function(state, text = NULL, detail = NULL) {
  key <- tolower(cops_or_dash(state, "unknown"))
  spec <- COPS_DATA_STATES[[key]] %||% COPS_DATA_STATES$unknown
  pill <- cops_ds_pill(text %||% spec$label, spec$kind)
  pill <- tagAppendAttributes(pill, `data-cops-state` = key)
  if (is.null(detail)) return(pill)
  tagList(pill, span(class = "cops-data-state-detail", detail))
}

#' Provenance stamp attached to a data group ("Agent · 2026-10-26 04:37Z").
#' `collected_at` is shown verbatim (operators compare it with other
#' timestamps); missing values read "not collected", never "now".
cops_source_stamp <- function(source, collected_at = NULL, stale = FALSE) {
  when <- cops_or_dash(collected_at, "")
  span(class = paste("cops-source-stamp", if (isTRUE(stale)) "is-stale" else NULL),
       title = if (nzchar(when)) sprintf("Source: %s, collected %s", source, when)
               else sprintf("Source: %s, not collected", source),
       span(class = "cops-source-stamp-source", source),
       span(class = "cops-source-stamp-sep", `aria-hidden` = "true", "\u00b7"),
       span(class = "cops-source-stamp-time",
            if (nzchar(when)) when else "not collected"),
       if (isTRUE(stale)) span(class = "cops-source-stamp-flag", "stale") else NULL)
}

#' Exact update-target scope for the agent Updates planner.
#'
#' Pure: derives the target set from the dry-run plan and the operator's
#' selection so the preview, review summary, button caption and
#' confirmation all describe the SAME set.  Single mode never expands
#' beyond the selected asset; fleet mode is exactly the planner's eligible
#' rows.  `rows` are the rows that will be dispatched (data.frame, may be
#' empty); `title` is the operator-facing sentence.
cops_agent_update_scope <- function(plan, mode, asset_id = "", asset_name = NULL) {
  eligible <- plan$eligible %||% data.frame()
  excluded <- plan$excluded %||% data.frame()
  version <- cops_or_dash(plan$version, "")
  if (identical(mode, "fleet")) {
    n <- if (is.data.frame(eligible)) nrow(eligible) else 0L
    return(list(kind = "fleet", version = version, rows = eligible,
                count = n, dispatchable = n > 0L,
                excluded = if (is.data.frame(excluded)) nrow(excluded) else 0L,
                title = sprintf("Update %d agent%s (fleet)", n, if (n == 1L) "" else "s"),
                reason = if (n > 0L) "" else "no eligible agents"))
  }
  aid <- cops_or_dash(asset_id, "")
  name <- cops_or_dash(asset_name, aid)
  all_rows <- if (is.data.frame(eligible) && is.data.frame(excluded) &&
                  nrow(eligible) && nrow(excluded)) rbind(eligible, excluded)
              else if (is.data.frame(eligible) && nrow(eligible)) eligible
              else if (is.data.frame(excluded) && nrow(excluded)) excluded
              else data.frame()
  hit <- if (nzchar(aid) && nrow(all_rows) && "asset_id" %in% names(all_rows))
    all_rows[all_rows$asset_id == aid, , drop = FALSE] else data.frame()
  if (!nzchar(aid)) {
    return(list(kind = "single", version = version, rows = data.frame(), count = 0L,
                dispatchable = FALSE, excluded = 0L,
                title = "Update 1 agent: (none selected)",
                reason = "no agent selected"))
  }
  if (!nrow(hit)) {
    return(list(kind = "single", version = version, rows = data.frame(), count = 0L,
                dispatchable = FALSE, excluded = 0L,
                title = sprintf("Update 1 agent: %s", name),
                reason = "selected agent is not in the fleet plan"))
  }
  ok_row <- identical(cops_or_dash(hit$reason[1L], ""), "ok")
  display <- cops_or_dash(hit$hostname[1L], name)
  list(kind = "single", version = version, rows = hit[1L, , drop = FALSE],
       count = if (ok_row) 1L else 0L, dispatchable = ok_row, excluded = if (ok_row) 0L else 1L,
       title = sprintf("Update 1 agent: %s", display),
       reason = if (ok_row) "" else gsub("_", " ", cops_or_dash(hit$reason[1L], "excluded")))
}

# ---------------------------------------------------------------------------
# Config workspaces
# ---------------------------------------------------------------------------
cops_config_badge <- function(text, icon_name = NULL, kind = "neutral") {
  span(class = paste("cops-config-badge", paste0("is-", kind)),
       if (!is.null(icon_name)) shiny::icon(icon_name) else NULL,
       text)
}

cops_config_workspace <- function(title, subtitle, ..., icon_name = "sliders-h",
                                  eyebrow = "Configuration workspace",
                                  badges = NULL, actions = NULL, class = NULL,
                                  compact = FALSE) {
  div(class = paste("cops-config-workspace", class),
    div(class = paste("cops-config-hero",
                      if (compact) "cops-config-hero-compact"),
      div(class = "cops-config-hero-copy",
        if (!compact)
          div(class = "cops-config-hero-icon", shiny::icon(icon_name)),
        div(
          div(class = "cops-config-eyebrow", eyebrow),
          tags$h2(title),
          tags$p(subtitle)
        )
      ),
      if (!is.null(badges) || !is.null(actions)) {
        div(class = "cops-config-hero-side",
          if (!is.null(badges)) div(class = "cops-config-badges", badges),
          if (!is.null(actions)) div(class = "cops-config-hero-actions", actions)
        )
      } else NULL
    ),
    div(class = "cops-config-workspace-body", ...)
  )
}

cops_config_panel <- function(title, ..., subtitle = NULL, icon_name = NULL,
                              actions = NULL, class = NULL) {
  div(class = paste("cops-config-panel", class),
    div(class = "cops-config-panel-head",
      div(class = "cops-config-panel-title",
        if (!is.null(icon_name)) span(class = "cops-config-panel-icon", shiny::icon(icon_name)) else NULL,
        div(tags$h3(title), if (!is.null(subtitle)) tags$p(subtitle) else NULL)
      ),
      if (!is.null(actions)) div(class = "cops-config-panel-actions", actions) else NULL
    ),
    div(class = "cops-config-panel-body", ...)
  )
}
