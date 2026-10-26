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
cops_ds_card <- function(title = NULL, ..., class = NULL, compact = FALSE) {
  body_class <- "cops-ds-card-body"
  if (isTRUE(compact)) body_class <- paste(body_class, "compact")
  tagList(
    div(class = paste("cops-ds-card", class),
      if (!is.null(title)) div(class = "cops-ds-card-header", title) else NULL,
      div(class = body_class, ...)
    )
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
  if (pct < 5 && v > 0) pct <- 5  # show a sliver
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
        style = sprintf("width:%.2f%%; %s", pct, fill)),
    div(class = "cops-ds-progress-text",
        span(class = "cops-ds-progress-label", label),
        span(class = "cops-ds-progress-cap", cap))
  )
}

# ---------------------------------------------------------------------------
# Empty / alert
# ---------------------------------------------------------------------------
cops_ds_empty <- function(text) div(class = "cops-ds-empty", text)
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
# Config workspaces
# ---------------------------------------------------------------------------
cops_config_badge <- function(text, icon_name = NULL, kind = "neutral") {
  span(class = paste("cops-config-badge", paste0("is-", kind)),
       if (!is.null(icon_name)) shiny::icon(icon_name) else NULL,
       text)
}

cops_config_workspace <- function(title, subtitle, ..., icon_name = "sliders-h",
                                  eyebrow = "Configuration workspace",
                                  badges = NULL, actions = NULL, class = NULL) {
  div(class = paste("cops-config-workspace", class),
    div(class = "cops-config-hero",
      div(class = "cops-config-hero-copy",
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
