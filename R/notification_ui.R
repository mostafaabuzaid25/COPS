# R/notification_ui.R — fast, lazy Config > Notifications UI

cops_notify_ui_time <- function(value) {
  v <- cops_or_dash(value, "")
  if (!nzchar(v)) return("—")
  cops_notify_fmt(v, "datetime")
}

cops_notify_empty_counts <- function() {
  list(open = 0L, pending = 0L, retrying = 0L, sending = 0L, failed = 0L,
       suppressed = 0L, reports = 0L, scope_pending = 0L,
       enabled_rules = 0L, unhealthy_rules = 0L)
}

cops_notify_status_pill <- function(status, extra_class = "") {
  status <- toupper(cops_or_dash(status, "UNKNOWN"))
  spec <- cops_notify_status_description(status)
  kind <- switch(status,
    SENT = "good", FAILED = "bad",
    PENDING = "info", SENDING = "info", RETRY = "warn",
    SUPPRESSED = "muted", "neutral")
  span(class = paste("cops-pill", paste0("cops-pill-", kind), extra_class),
       `aria-label` = spec$label, spec$label)
}

cops_notify_state_pill <- function(kind, text) {
  span(class = paste("cops-pill", paste0("cops-pill-", kind)), text)
}

cops_notify_status_description <- function(status) {
  desc <- switch(status,
    SENT = list(label = "Accepted", why = "Local sendmail accepted the message."),
    FAILED = list(label = "Failed", why = "All delivery attempts failed; inspect the error."),
    RETRY = list(label = "Retrying", why = "Will retry until the attempt cap."),
    SENDING = list(label = "Sending", kind = "info",
                   why = "Handoff to local sendmail in progress."),
    PENDING = list(label = "Pending", why = "Queued and waiting for the worker."),
    SUPPRESSED = list(label = "Suppressed", why = "Skipped by rules or flood protection."),
    list(label = status, why = ""))
  desc$label <- cops_or_dash(desc$label, status)
  desc
}

cops_notify_config_status_ui <- function() {
  status <- COPS_NOTIFICATION_CONFIG_STATUS
  if (is.null(status) || isTRUE(status$ok)) return(NULL)
  div(class = "cops-banner cops-banner-warn",
    sprintf("Saved configuration is invalid and was not applied: %s",
      cops_or_dash(status$error, "unknown error")))
}

cops_notify_fmt_cell <- function(value) {
  cell_value <- cops_or_dash(value, "—")
  span(title = cell_value, cell_value)
}

# --- Repeat-interval presets (map onto stored repeat_days/hours/minutes) ----
COPS_NOTIFY_INTERVAL_PRESETS <- c(
  "Immediate (0)" = "immediate",
  "Every 5 minutes" = "5m",
  "Every 15 minutes" = "15m",
  "Hourly" = "1h",
  "Every 2 hours" = "2h",
  "Daily" = "1d",
  "Weekly" = "7d",
  "Custom…" = "custom")

cops_notify_interval_preset <- function(days, hours, minutes) {
  d <- suppressWarnings(as.integer(days)[1]); h <- suppressWarnings(as.integer(hours)[1])
  m <- suppressWarnings(as.integer(minutes)[1])
  if (is.na(d)) d <- 0L; if (is.na(h)) h <- 0L; if (is.na(m)) m <- 0L
  if (d == 0L && h == 0L && m == 0L) return("immediate")
  if (d == 0L && h == 0L && m == 5L) return("5m")
  if (d == 0L && h == 0L && m == 15L) return("15m")
  if (d == 0L && h == 1L && m == 0L) return("1h")
  if (d == 0L && h == 2L && m == 0L) return("2h")
  if (d == 1L && h == 0L && m == 0L) return("1d")
  if (d == 7L && h == 0L && m == 0L) return("7d")
  "custom"
}

#' preset key -> c(days, hours, minutes); NULL for custom/unknown
cops_notify_interval_from_preset <- function(key) {
  switch(cops_or_dash(key, ""),
    immediate = c(0L, 0L, 0L), `5m` = c(0L, 0L, 5L), `15m` = c(0L, 0L, 15L),
    `1h` = c(0L, 1L, 0L), `2h` = c(0L, 2L, 0L), `1d` = c(1L, 0L, 0L),
    `7d` = c(7L, 0L, 0L), NULL)
}

# --- Snapshot ---------------------------------------------------------------
cops_notify_ui_snapshot <- function(include_recent = FALSE, status = "ALL", limit = 25L) {
  if (!status %in% c("ALL", COPS_NOTIFY_STATUS_ORDER)) {
    stop("Unsupported delivery status")
  }
  con <- cops_notify_db(read_only = TRUE)
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  counts <- DBI::dbGetQuery(con,
    "SELECT
      (SELECT COUNT(*) FROM events WHERE status='OPEN') AS open,
      (SELECT COUNT(*) FROM outbox WHERE status='PENDING') AS pending,
      (SELECT COUNT(*) FROM outbox WHERE status='RETRY') AS retrying,
      (SELECT COUNT(*) FROM outbox WHERE status='SENDING') AS sending,
      (SELECT COUNT(*) FROM outbox WHERE status='FAILED') AS failed,
      (SELECT COUNT(*) FROM outbox WHERE status='SUPPRESSED') AS suppressed,
      (SELECT COUNT(*) FROM report_runs) AS reports,
      (SELECT COUNT(*) FROM notification_rule_transitions WHERE status='PENDING') AS scope_pending,
      (SELECT COUNT(*) FROM notification_rules WHERE enabled=1 AND deleted_at IS NULL) AS enabled_rules,
      (SELECT COUNT(*) FROM notification_rules WHERE enabled=1 AND deleted_at IS NULL
         AND evaluation_status NOT IN ('OK','NEVER')) AS unhealthy_rules")
  counts <- as.list(counts[1, , drop = FALSE])
  recent <- data.frame()
  if (include_recent) {
    limit <- suppressWarnings(as.integer(limit %||% 25L))
    if (length(limit) != 1L || is.na(limit)) limit <- 25L
    limit <- max(5L, min(100L, limit))
    recent <- DBI::dbGetQuery(con,
      paste0("SELECT message_id, created_at, recipient, subject, status, transport,
        attempt_count, next_attempt_at, sent_at, error_summary FROM outbox",
        if (status != "ALL") " WHERE status = ?" else "",
        " ORDER BY created_at DESC LIMIT ?"),
      params = if (status != "ALL") list(status, limit) else list(limit))
  }
  list(counts = counts, recent = recent, checked_at = Sys.time())
}

# --- Overview -----------------------------------------------------------------
cops_notify_overview_card <- function(title, badge = NULL, ...) {
  div(class = "cops-ds-card compact",
    div(class = "cops-ds-card-header", title,
        if (!is.null(badge)) div(style = "margin-left:auto;", badge)),
    div(class = "cops-ds-card-body", ...))
}

cops_notify_overview_panel <- function(snapshot, mail, worker, db_error = "",
                                       can_test = FALSE, can_manage = FALSE) {
  counts <- snapshot$counts %||% cops_notify_empty_counts()
  db_failed <- nzchar(cops_or_dash(db_error, ""))
  na <- cops_notify_fmt_cell

  # Service: enabled flag, config path, validity
  cfg_status <- COPS_NOTIFICATION_CONFIG_STATUS
  cfg_path <- tryCatch(cops_notification_config_path(), error = function(e) "notifications.yml")
  service_card <- cops_notify_overview_card("Service",
    badge = if (isTRUE(cops_notify_enabled())) cops_notify_state_pill("good", "ENABLED")
            else cops_notify_state_pill("muted", "DISABLED"),
    cops_ds_dl(
      cops_ds_kv("Config file", tags$code(cfg_path)),
      if (is.null(cfg_status) || isTRUE(cfg_status$ok)) {
        cops_ds_kv("Status", cops_notify_state_pill("good", "VALID"))
      } else {
        tagList(
          cops_ds_kv("Status", cops_notify_state_pill("bad", "INVALID")),
          div(class = "cops-banner cops-banner-warn",
              sprintf("configuration is invalid: %s",
                      cops_or_dash(cfg_status$error, "unknown error"))))
      }))

  # Transport
  transport_card <- cops_notify_overview_card("Transport",
    badge = if (isTRUE(mail$ready)) cops_notify_state_pill("good", "AVAILABLE")
            else cops_notify_state_pill("bad", "NOT READY"),
    cops_ds_dl(
      cops_ds_kv("Sendmail", tags$code(cops_or_dash(mail$sendmail_path, "—"))),
      cops_ds_kv("Postfix", if (isTRUE(mail$postfix_active)) "active" else "not detected")),
    p(class = "cops-muted", cops_or_dash(mail$reason, "")),
    if (isTRUE(mail$ready)) {
      p(class = "cops-notify-help", icon("circle-info"),
        "Inbox delivery is not verified; local sendmail acceptance only.")
    })

  # Worker
  stale <- !isTRUE(worker$healthy)
  worker_card <- cops_notify_overview_card("Worker",
    badge = if (isTRUE(worker$healthy)) cops_notify_state_pill("good", "RUNNING")
            else cops_notify_state_pill("warn", "STALE"),
    cops_ds_dl(
      cops_ds_kv("Last heartbeat", na(worker$checked_at)),
      cops_ds_kv("Rules evaluated", as.character(worker$rules %||% 0L))),
    if (stale) p(class = "cops-notify-help", icon("triangle-exclamation"),
      "Worker heartbeat is stale — deliveries and digests may be delayed."),
    if (nzchar(cops_or_dash(worker$detail, "")))
      p(class = "cops-muted", worker$detail))

  # Delivery backlog — each count links through to the Deliveries section
  # (data-notify-goto resolved by www/admin-sections.js).
  backlog_link <- function(value, label, status_key) {
    tags$a(href = "#", class = "cops-ds-kpi cops-kpi-link",
      `data-notify-goto` = "deliveries",
      `data-notify-status` = status_key,
      span(class = "cops-ds-kpi-value", value),
      span(class = "cops-ds-kpi-label", label))
  }
  backlog_card <- cops_notify_overview_card("Delivery backlog",
    badge = if (counts$failed > 0L) cops_notify_state_pill("bad", paste(counts$failed, "FAILED"))
            else cops_notify_state_pill("good", "HEALTHY"),
    if (db_failed) {
      div(class = "cops-banner cops-banner-warn",
          sprintf("Database unavailable: %s", db_error))
    } else {
      div(class = "cops-ds-kpi-grid",
        backlog_link(counts$pending, "Pending", "PENDING"),
        backlog_link(counts$retrying, "Retrying", "RETRY"),
        backlog_link(counts$sending, "Sending", "SENDING"),
        backlog_link(counts$failed, "Failed", "FAILED"),
        backlog_link(counts$suppressed, "Suppressed", "SUPPRESSED"))
    })

  # Rules health — counts link to the Rules section.
  rules_card <- cops_notify_overview_card("Rules health",
    badge = if (counts$unhealthy_rules > 0L) cops_notify_state_pill("warn", "UNHEALTHY")
            else cops_notify_state_pill("good", "HEALTHY"),
    if (db_failed) div(class = "cops-muted", "—") else {
      tagList(
        cops_ds_dl(
          cops_ds_kv("Enabled rules", as.character(counts$enabled_rules)),
          cops_ds_kv("Unhealthy", as.character(counts$unhealthy_rules)),
          cops_ds_kv("Pending transitions", as.character(counts$scope_pending))),
        tags$a(href = "#", class = "cops-notify-goto cops-muted",
               `data-notify-goto` = "rules", "Open the rule catalog →"))
    })

  # Recent activity — last 8 outbox rows
  recent <- snapshot$recent %||% data.frame()
  recent_card <- cops_notify_overview_card("Recent activity",
    if (db_failed) div(class = "cops-muted", "—")
    else if (nrow(recent) == 0) div(class = "cops-muted", "No delivery activity yet.")
    else tags$table(class = "table cops-table cops-notify-delivery-table",
      tags$caption("Last 8 queued notification messages"),
      tags$thead(tags$tr(
        tags$th(scope = "col", "Queued"),
        tags$th(scope = "col", "Recipient"),
        tags$th(scope = "col", "Subject"),
        tags$th(scope = "col", "Status"))),
      tags$tbody(lapply(seq_len(nrow(recent)), function(i) {
        r <- recent[i, ]
        tags$tr(
          tags$td(na(cops_notify_ui_time(r$created_at))),
          tags$td(na(cops_admin_mask_recipient(r$recipient))),
          tags$td(na(r$subject)),
          tags$td(cops_notify_status_pill(r$status)))
      }))))

  operation_card <- cops_notify_overview_card("Operation",
    div(class = "cops-notify-operation-copy",
      p(icon("circle-info"), "Notifications are dispatched by the cops-notify
        worker. The outbox queue retries failed deliveries and enforces
        per-recipient caps before local sendmail is invoked.")),
    div(class = "cops-notify-actions",
      if (can_test) cops_action_button("cfg_notify_test", "Send test email",
        icon = icon("paper-plane"), class = "cops-ds-btn cops-ds-btn-primary"),
      if (can_manage) tagList(
        cops_action_button("cfg_notify_process", "Process outbox", icon = icon("forward"),
                     class = "cops-ds-btn cops-ds-btn-outline"),
        cops_action_button("cfg_notify_weekly", "Run weekly report", icon = icon("file-lines"),
                     class = "cops-ds-btn cops-ds-btn-outline")),
      if (!can_test && !can_manage) span(class = "cops-muted", "Read-only access.")))

  how_it_works <- div(class = "cops-ds-card compact",
    div(class = "cops-ds-card-header", "How this system behaves"),
    div(class = "cops-ds-card-body cops-notify-help",
      tags$ul(
        tags$li(icon("database"), "Every outgoing mail is first recorded in the outbox queue, then handed to local sendmail by the worker."),
        tags$li(icon("shield-halved"), "Per-recipient flood protection caps sends per hour and per queue depth."),
        tags$li(icon("rotate"), "Failed deliveries retry with the configured delays until the attempt cap, then mark FAILED."),
        tags$li(icon("circle-info"), "Acceptance by local sendmail confirms submission only — it is not an inbox-delivery guarantee."))))

  div(
    if (!isTRUE(cops_notify_enabled())) {
      div(class = "cops-banner cops-banner-warn",
        "Notifications are disabled. Set 'Enable notifications' in Settings & Routing to activate delivery.")
    },
    div(class = "cops-notify-overview-grid",
      service_card, transport_card, worker_card, backlog_card, rules_card,
      operation_card),
    recent_card,
    how_it_works
  )
}

# --- Deliveries ---------------------------------------------------------------
COPS_NOTIFY_DELIVERY_STATUS_CHOICES <- c(
  "All statuses" = "ALL", "Pending" = "PENDING", "Retrying" = "RETRY",
  "Sending" = "SENDING", "Accepted" = "SENT", "Failed" = "FAILED",
  "Suppressed" = "SUPPRESSED")

COPS_NOTIFY_DELIVERY_RANGE_CHOICES <- c(
  "Last 24 hours" = "24h", "Last 7 days" = "7d",
  "Last 30 days" = "30d", "All time" = "all")

COPS_NOTIFY_DELIVERY_PAGE_SIZES <- c(25L, 50L, 100L)

#' JS-safe identifier for inline row-action inputs.
cops_notify_js_id <- function(x) gsub("[^A-Za-z0-9_.:-]", "", cops_or_dash(x, ""))

#' Feed/template display label — single definition in notification_config.R
#' (was duplicated here and in notification_email.R).

#' Filter bar for the deliveries audit table — the status/search/range inputs
#' live in the static shell (they survive lazy re-renders and keep focus while
#' typing); only the type select is rendered lazily because its choices come
#' from the outbox.
cops_notify_delivery_filterbar <- function() {
  div(class = "cops-notify-filterbar", role = "search",
    `aria-label` = "Delivery filters",
    selectInput("notify_delivery_status", "Status",
      choices = COPS_NOTIFY_DELIVERY_STATUS_CHOICES,
      selectize = FALSE, width = "150px"),
    textInput("notify_delivery_search", "Search recipient or subject",
      placeholder = "recipient or subject contains…", width = "240px"),
    selectInput("notify_delivery_range", "Date range",
      choices = COPS_NOTIFY_DELIVERY_RANGE_CHOICES,
      selectize = FALSE, width = "150px"),
    div(class = "cops-notify-filter-actions",
      cops_action_button("notify_delivery_refresh", "Refresh", icon = icon("sync"),
                   class = "btn btn-default btn-sm")),
    # Saved filters — chips drive the existing status/range controls.
    div(class = "cops-admin-chip-row", role = "group",
        `aria-label` = "Saved filters",
      tags$button(type = "button", class = "cops-admin-chip",
        `data-delivery-status` = "FAILED", "Failed"),
      tags$button(type = "button", class = "cops-admin-chip",
        `data-delivery-status` = "RETRY", "Retrying"),
      tags$button(type = "button", class = "cops-admin-chip",
        `data-delivery-status` = "SUPPRESSED", "Suppressed"),
      tags$button(type = "button", class = "cops-admin-chip",
        `data-delivery-status` = "ALL", `data-delivery-range` = "24h",
        "Recent (24h)")),
    # Static honesty note — outside the lazy panel so it shows even when the
    # outbox cannot be read.
    div(class = "cops-muted cops-notify-acceptance-note",
      icon("circle-info"),
      " Transport acceptance by local sendmail confirms submission only — it is not an inbox-delivery guarantee."))
}

cops_notify_delivery_type_select <- function(current, template_choices) {
  tpl <- c("All types" = "ALL",
           stats::setNames(template_choices,
                           vapply(template_choices, cops_notify_feed_label,
                                  character(1))))
  selectInput("notify_delivery_template", "Type",
    choices = tpl, selected = cops_or_dash(current, "ALL"),
    selectize = FALSE, width = "190px")
}

cops_notify_delivery_panel <- function(rows, total = nrow(rows), offset = 0L,
                                       page_size = 25L, filters = list(),
                                       template_choices = character(0),
                                       can_manage = FALSE) {
  rows <- rows %||% data.frame()
  total <- as.integer(total %||% 0L)
  page_size <- max(1L, as.integer(page_size %||% 25L))
  offset <- max(0L, as.integer(offset %||% 0L))
  pages <- max(1L, ceiling(total / page_size))
  page <- min(floor(offset / page_size) + 1L, pages)
  from <- if (total == 0L) 0L else offset + 1L
  to <- min(offset + nrow(rows), total)

  tbl <- if (nrow(rows) == 0) {
    div(class = "cops-notify-empty",
        icon("inbox"),
        p("No deliveries match the current filters."))
  } else {
    div(class = "table-responsive",
      tags$table(class = "table cops-table cops-notify-delivery-table",
        tags$caption(
          "Queued notification messages. Accepted by local sendmail ≠ inbox delivery."),
        tags$thead(tags$tr(
          tags$th(scope = "col", "Queued"),
          tags$th(scope = "col", "Recipient"),
          tags$th(scope = "col", "Subject"),
          tags$th(scope = "col", "Type"),
          tags$th(scope = "col", "Status"),
          tags$th(scope = "col", "Attempts"),
          tags$th(scope = "col", "Last error"),
          tags$th(scope = "col", "Next retry"),
          tags$th(scope = "col", "Transport acceptance"),
          tags$th(scope = "col", "Incident"),
          tags$th(scope = "col", "Actions"))),
        tags$tbody(lapply(seq_len(nrow(rows)), function(i) {
          r <- rows[i, ]
          status <- toupper(cops_or_dash(r$status, ""))
          err <- cops_or_dash(r$error_summary, "")
          err_short <- if (nchar(err) > 60L) paste0(substr(err, 1, 57), "…") else err
          next_retry <- switch(status,
            RETRY = cops_notify_ui_time(r$next_attempt_at),
            SENDING = "In flight", "—")
          transport_cell <- if (nzchar(cops_or_dash(r$transport, ""))) {
            tagList(
              div(cops_display_label(r$transport)),
              if (nzchar(cops_or_dash(r$transport_id, "")))
                tags$small(class = "cops-muted",
                           style = "font-family:var(--cops-mono);",
                           r$transport_id))
          } else span(class = "cops-muted", "—")
          mid <- cops_notify_js_id(r$message_id)
          eid <- cops_notify_js_id(r$event_id)
          actions <- tagList(
            tags$a(href = "#", class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline",
                   role = "button",
                   `aria-label` = paste("Open delivery", r$message_id),
                   onclick = sprintf(
                     "Shiny.setInputValue('notify_delivery_open','%s',{priority:'event'});return false;",
                     mid), "Details"),
            if (identical(status, "FAILED") && can_manage)
              tags$a(href = "#", class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline",
                     role = "button",
                     `aria-label` = paste("Retry delivery", r$message_id),
                     onclick = sprintf(
                       "Shiny.setInputValue('notify_delivery_retry','%s',{priority:'event'});return false;",
                       mid), "Retry"))
          tags$tr(
            tags$td(cops_notify_ui_time(r$created_at)),
            # List rows show a masked recipient — the full address is only
            # inside the per-row Details modal (never in title/aria).
            tags$td(cops_admin_mask_recipient(r$recipient)),
            tags$td(span(title = r$subject,
                         if (nchar(cops_or_dash(r$subject, "")) > 70)
                           paste0(substr(r$subject, 1, 67), "…") else r$subject)),
            tags$td(cops_notify_feed_label(r$template)),
            tags$td(cops_notify_status_pill(status)),
            tags$td(suppressWarnings(
              ifelse(is.na(as.integer(r$attempt_count)), 0L,
                     as.integer(r$attempt_count)))),
            tags$td(if (nzchar(err)) span(title = err, err_short)
                    else span(class = "cops-muted", "—")),
            tags$td(next_retry),
            tags$td(transport_cell),
            tags$td(if (nzchar(eid))
              tags$a(href = "#", class = "cops-notify-event-link",
                     onclick = sprintf(
                       "Shiny.setInputValue('notify_event_open','%s',{priority:'event'});return false;",
                       eid), r$event_id)
              else span(class = "cops-muted", "—")),
            tags$td(div(class = "cops-ds-flex-row", actions)))
        }))))
  }

  legend <- div(class = "cops-notify-help",
    strong("Delivery states:"),
    " Pending → accepted for queueing · Retrying → awaiting next attempt · ",
    "Sending → handoff in progress · Accepted → handed to local sendmail · ",
    "Failed → attempts exhausted · Suppressed → filtered by policy. ",
    "Accepted by sendmail confirms submission, not inbox delivery.")

  prev_btn <- actionButton("notify_delivery_prev", "‹ Prev",
                           class = "btn btn-default btn-sm")
  next_btn <- actionButton("notify_delivery_next", "Next ›",
                           class = "btn btn-default btn-sm")
  if (page <= 1L) prev_btn$attribs$disabled <- "disabled"
  if (page >= pages) next_btn$attribs$disabled <- "disabled"
  pagination <- div(class = "cops-notify-pagination",
    span(class = "cops-notify-pagination-info",
         `aria-live` = "polite",
         sprintf("Showing %d–%d of %d", from, to, total)),
    div(class = "cops-notify-pagination-controls",
      selectInput("notify_delivery_page_size", "Rows per page",
        choices = stats::setNames(COPS_NOTIFY_DELIVERY_PAGE_SIZES,
                                  COPS_NOTIFY_DELIVERY_PAGE_SIZES),
        selected = page_size, selectize = FALSE, width = "90px"),
      prev_btn, next_btn))

  div(class = "cops-ds-card compact",
    div(class = "cops-ds-card-header", "Delivery Audit",
        div(style = "margin-left:auto;", class = "cops-muted",
            sprintf("%d message%s", total, if (total == 1L) "" else "s"))),
    div(class = "cops-ds-card-body",
      cops_notify_delivery_type_select(filters$template, template_choices),
      tbl, legend, pagination))
}

# --- Templates ---------------------------------------------------------------
cops_notify_templates_panel <- function(can_test = FALSE, selected = NULL) {
  template_names <- names(COPS_NOTIFICATION_TEMPLATES)
  choices <- stats::setNames(template_names,
    vapply(template_names, cops_notify_feed_label, character(1)))
  selected <- cops_or_dash(selected, template_names[1])
  if (!selected %in% template_names) selected <- template_names[1]
  div(class = "cops-ds-card compact",
    div(class = "cops-ds-card-header", "Notification Templates",
      div(style = "margin-left:auto;",
        if (isTRUE(can_test)) {
          cops_action_button("notify_template_test", "Send test email",
            icon = icon("paper-plane"),
            class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-primary")
        })),
    div(class = "cops-ds-card-body",
      p(class = "cops-muted",
        "Every email is rendered from one structured message contract. Pick a template to preview the branded HTML, the plain-text body, and a rendered-output checks strip."),
      div(class = "cops-notify-template-grid",
        div(class = "cops-notify-template-list",
          radioButtons("notify_template_choice", "Template",
            choices = choices, selected = selected)),
        div(class = "cops-notify-template-preview",
          uiOutput("notify_template_preview")))))
}

#' Rendered-output checks strip: pass/fail pills.
cops_notify_template_checks <- function(rendered) {
  html <- cops_or_dash(rendered$html, "")
  text <- cops_or_dash(rendered$text, "")
  subject <- cops_or_dash(rendered$subject, "")
  size_kb <- nchar(html, type = "bytes") / 1024
  tone_labels <- if (exists("COPS_EMAIL_TONES"))
    vapply(COPS_EMAIL_TONES, `[[`, character(1), "label") else character(0)
  tone_present <- any(vapply(tone_labels, function(l) grepl(l, html, fixed = TRUE), logical(1)))
  no_entities <- !grepl("&(amp|lt|gt|quot|#\\d+);", text)
  link_hosts <- regmatches(html, gregexpr('https://[^/"\\s&<]+', html))[[1]]
  link_hosts <- unique(sub("^https://", "", link_hosts))
  site_host <- tryCatch(cops_or_dash(cops_site()$fnd, ""), error = function(e) "")
  link_ok <- length(link_hosts) == 0 ||
    (nzchar(site_host) && all(link_hosts == site_host))
  pill <- function(ok, label, detail = "") {
    span(class = paste("cops-ds-pill", if (isTRUE(ok)) "good" else "bad"),
         title = detail,
         paste0(if (isTRUE(ok)) "PASS" else "FAIL", " · ", label))
  }
  checks <- list(
    list(ok = size_kb < 200, label = sprintf("HTML %.1f KB", size_kb),
         detail = "HTML body under 200 KB"),
    list(ok = tone_present, label = "tone label",
         detail = "Branded tone label present in the HTML"),
    list(ok = no_entities, label = "text has no HTML entities",
         detail = "Plain-text body is entity-free"),
    list(ok = nchar(subject) <= 120,
         label = sprintf("subject %d ≤ 120", nchar(subject)),
         detail = "Subject line within the 120-char guideline"),
    list(ok = link_ok,
         label = if (length(link_hosts)) paste("link host", link_hosts[1])
                 else "no links",
         detail = "All links point at this deployment's host"))
  passed <- Filter(function(c) isTRUE(c$ok), checks)
  failed <- Filter(function(c) !isTRUE(c$ok), checks)
  group <- function(title, items, cls) {
    if (!length(items)) return(NULL)
    div(class = paste("cops-tpl-check-group", cls),
      div(class = "cops-tpl-check-group-label", title),
      tagList(lapply(items, function(c) pill(c$ok, c$label, c$detail))))
  }
  tagList(
    group("Warnings & errors", failed, "is-fail"),
    group("Passing", passed, "is-pass"))
}

cops_notify_template_preview <- function(template, rendered) {
  label <- cops_notify_feed_label(template)
  div(class = "cops-notify-template-detail",
    div(class = "cops-notify-template-head",
      tags$h5(label),
      div(class = "cops-muted", style = "font-family:var(--cops-mono);",
          cops_or_dash(rendered$subject, "(no subject)"))),
    div(class = "cops-notify-template-controls",
      radioButtons("notify_template_mode", "View",
        choices = c("HTML" = "html", "Plain text" = "text"),
        selected = "html", inline = TRUE),
      radioButtons("notify_template_width", "Width",
        choices = c("Desktop 680" = "680", "Mobile 360" = "360"),
        selected = "680", inline = TRUE),
      selectInput("notify_template_zoom", "Zoom",
        choices = c("50%" = "0.5", "75%" = "0.75", "100%" = "1",
                    "125%" = "1.25", "150%" = "1.5"),
        selected = "1", selectize = FALSE, width = "90px")),
    div(class = "cops-notify-template-checks",
        `aria-label` = "Rendered output checks",
        cops_notify_template_checks(rendered)),
    tags$script(HTML(
      "if(!window.__copsNotifyTplWidth){window.__copsNotifyTplWidth=true;",
      "document.addEventListener('change',function(e){",
      "if(e.target&&e.target.name==='notify_template_width'){",
      "var f=document.querySelector('.cops-notify-template-frame');",
      "if(f){f.style.width=e.target.value+'px';}}});}")),
    tags$script(HTML(
      "if(!window.__copsNotifyTplZoom){window.__copsNotifyTplZoom=true;",
      "document.addEventListener('change',function(e){",
      "if(e.target&&e.target.id==='notify_template_zoom'){",
      "var f=document.querySelector('.cops-notify-template-frame');",
      "var z=parseFloat(e.target.value)||1;",
      "if(f){f.style.transform='scale('+z+')';f.style.transformOrigin='top left';}}});}")),
    conditionalPanel("input.notify_template_mode !== 'text'",
      div(class = "cops-notify-template-viewport", tabindex = "0",
          role = "region", `aria-label` = paste(label, "HTML preview viewport"),
        tags$iframe(class = "cops-notify-template-frame",
                    `aria-label` = paste(label, "HTML preview"),
                    sandbox = "allow-same-origin",
                    srcdoc = rendered$html,
                    style = "width:680px;"))),
    conditionalPanel("input.notify_template_mode === 'text'",
      tags$pre(class = "cops-notify-template-text", rendered$text)),
    div(class = "cops-notify-send-note",
      icon("circle-info"),
      " Preview renders sample data only. Send test email is a separate action that sends real mail to the pinned test recipient — it never previews."))
}

# --- Settings & Routing -------------------------------------------------------
cops_notify_settings_panel <- function(errors = list(), saved = NULL) {
  test_pinned <- nzchar(trimws(Sys.getenv("COPS_NOTIFY_TEST_RECIPIENT", "")))
  test_input <- textInput("cfg_notify_test_recipient", "Test recipient",
    value = cops_notify_test_recipient())
  if (test_pinned) {
    test_input$children[[2]]$attribs$readonly <- "readonly"
    test_input$children[[2]]$attribs[["aria-describedby"]] <- "cfg_notify_test_policy"
  }
  retry_minutes <- as.numeric(unlist(COPS_NOTIFICATION_CFG$delivery$retry_minutes %||% c(5, 15, 30)))
  retry_minutes <- retry_minutes[is.finite(retry_minutes) & retry_minutes >= 0]
  retry_policy <- if (length(retry_minutes)) paste0(
    "Configured retry delays: ", paste(retry_minutes, collapse = ", "), " minutes.") else
    "No retry delays are configured."
  group_items <- lapply(names(COPS_NOTIFICATION_CFG$groups), function(nm) {
    group <- COPS_NOTIFICATION_CFG$groups[[nm]]
    addresses <- trimws(as.character(unlist(group$recipients %||% list())))
    addresses <- unique(addresses[nzchar(addresses)])
    recipients <- paste(addresses, collapse = "\n")
    gid <- paste0("cfg_notify_group_", nm, "_recipients")
    err <- errors[[nm]] %||% character(0)
    textarea <- textAreaInput(gid, "Recipients", value = recipients, rows = 3,
      resize = "vertical", placeholder = "one email address per line")
    if (length(err)) {
      textarea$children[[2]]$attribs[["aria-describedby"]] <- paste0(gid, "_err")
      textarea$children[[2]]$attribs[["aria-invalid"]] <- "true"
    }
    tags$details(class = "cops-notify-routing-group",
      tags$summary(
        span(class = "cops-notify-routing-name", cops_display_label(nm)),
        cops_ds_pill(if (!isTRUE(group$enabled)) "Disabled" else
          if (!length(addresses)) "No recipients" else paste(length(addresses), "recipient(s)"),
          if (!isTRUE(group$enabled)) "neutral" else if (!length(addresses)) "warn" else "good")),
      div(class = "cops-notify-routing-body",
        checkboxInput(paste0("cfg_notify_group_", nm, "_enabled"), "Enabled",
                      value = isTRUE(group$enabled)),
        textarea,
        if (length(err))
          div(id = paste0(gid, "_err"), class = "cops-notify-field-error",
              role = "alert", paste(err, collapse = " "))))
  })
  feed_descriptions <- c(
    critical_alerts = "Critical incident severity policy.",
    high_alerts = "High incident severity policy.",
    warning_digest = "Warning summaries and aggregation.",
    recovery_alerts = "Recovery events after an incident clears.",
    sel_alerts = "Hardware system event log alerts.",
    slurm_alerts = "Scheduler and job events.",
    slurm_activity = "Slurm activity (PLANNED/RESERVED/power transitions — digest only).",
    maintenance_actions = "Drain and resume actions.",
    power_actions = "Node power actions.",
    hardware_alerts = "Hardware, storage, and connectivity events.",
    security_alerts = "Security and account events.",
    collection_alerts = "Collection failures and stale observations.",
    audit_alerts = "Audited operational and security actions.",
    workload_alerts = "Login-node workload policy findings.",
    daily_digest = "Scheduled daily activity summary.",
    weekly_report = "Scheduled weekly incident report.")
  # Any enabled feed with no enabled recipient group that has addresses can
  # never deliver — flag it on the feed card instead of failing silently.
  any_recipients <- any(vapply(COPS_NOTIFICATION_CFG$groups, function(g) {
    isTRUE(g$enabled) &&
      length(trimws(as.character(unlist(g$recipients %||% list())))) > 0
  }, logical(1)))
  feed_pick <- function(nm, field, choices, rule) {
    value <- suppressWarnings(as.integer(rule[[field]] %||% 0L))[1]
    if (is.na(value) || !value %in% choices) value <- 0L
    pick <- selectInput(paste0("cfg_notify_rule_", nm, "_", field), NULL,
      choices = stats::setNames(choices, choices), selected = value,
      selectize = FALSE, width = "100%")
    pick$children[[2]]$attribs[["aria-label"]] <-
      paste(cops_display_label(nm), cops_display_label(field))
    pick
  }
  rule_items <- lapply(names(COPS_NOTIFICATION_CFG$rules), function(nm) {
    rule <- COPS_NOTIFICATION_CFG$rules[[nm]]
    description <- unname(feed_descriptions[nm])
    is_report <- nm %in% c("daily_digest", "weekly_report")
    interval_s <- tryCatch(cops_notify_rule_interval_s(rule),
                           error = function(e) 0)
    overridden <- is.finite(interval_s) && interval_s > 0
    preset <- cops_notify_interval_preset(rule$repeat_days, rule$repeat_hours,
                                          rule$repeat_minutes)
    preset_id <- paste0("cfg_notify_rule_", nm, "_preset")
    div(class = paste("cops-notify-feed",
          if (isTRUE(rule$enabled) && !any_recipients) "is-warning" else ""),
      div(class = "cops-notify-feed-head",
        checkboxInput(paste0("cfg_notify_rule_", nm),
          if (identical(nm, "slurm_activity"))
            "Slurm activity (PLANNED/RESERVED/power transitions — digest only)"
          else cops_display_label(nm),
          value = isTRUE(rule$enabled)),
        span(class = paste("cops-pill",
              if (overridden) "cops-pill-info" else "cops-pill-muted"),
             title = if (overridden)
               "This feed overrides its native schedule with a digest interval."
               else "This feed uses its native behavior (immediate for event feeds, built-in clock for reports).",
             if (overridden) "Digest interval" else "Native schedule"),
        if (isTRUE(rule$enabled) && !any_recipients)
          span(class = "cops-pill cops-pill-bad",
               title = "This feed is enabled but no enabled recipient group has any address — it can never deliver.",
               "No recipients")),
      if (length(description) && !is.na(description)) p(class = "cops-muted", description),
      div(class = "cops-notify-feed-interval",
        span(class = "cops-notify-feed-interval-label", "Repeat"),
        local({
          pick <- selectInput(preset_id, NULL,
            choices = COPS_NOTIFY_INTERVAL_PRESETS,
            selected = preset, selectize = FALSE, width = "180px")
          pick$children[[2]]$attribs[["aria-label"]] <-
            paste(nm, "repeat interval preset")
          pick
        })),
      conditionalPanel(
        condition = sprintf("input.%s == 'custom'", preset_id),
        div(class = "cops-notify-feed-interval",
          span(class = "cops-notify-feed-interval-label", "Repeat every"),
          div(class = "cops-notify-feed-interval-field",
            feed_pick(nm, "repeat_days", 0:30, rule), tags$span("dd")),
          div(class = "cops-notify-feed-interval-field",
            feed_pick(nm, "repeat_hours", 0:23, rule), tags$span("hh")),
          div(class = "cops-notify-feed-interval-field",
            feed_pick(nm, "repeat_minutes", 0:59, rule), tags$span("mm")))),
      p(class = "cops-notify-feed-interval-hint cops-muted",
        if (is_report) "Immediate keeps the built-in clock schedule."
        else "Immediate sends each event as it happens."))
  })

  tagList(
    h4("Notification Settings"),
    p(class = "cops-muted",
      "Choose which events generate mail, where they go, and how many messages each recipient can receive."),
    cops_notify_config_status_ui(),
    div(class = "cops-notify-settings-grid",
        `data-cops-draft-scope` = "comms-routing",
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "General & Flood Protection"),
        div(class = "cops-ds-card-body",
          checkboxInput("cfg_notify_enabled", "Enable notifications", value = cops_notify_enabled()),
          test_input,
          if (test_pinned) p(id = "cfg_notify_test_policy", class = "cops-notify-help",
            "Test mail is restricted to this recipient by the deployment configuration."),
          selectizeInput("cfg_notify_display_timezone", "Display timezone",
            choices = OlsonNames(),
            selected = cops_or_dash(COPS_NOTIFICATION_CFG$display_timezone,
                                    cops_notify_display_tz()),
            options = list(maxOptions = 600)),
          numericInput("cfg_notify_max_per_hour", "Maximum emails per recipient / hour",
            value = COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour %||% 60,
            min = 1, max = 1000, step = 1),
          numericInput("cfg_notify_max_pending", "Maximum queued per recipient",
            value = COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient %||% 50,
            min = 1, max = 1000, step = 1),
          p(class = "cops-muted", retry_policy))),
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Event Feeds"),
        div(class = "cops-ds-card-body",
          p(class = "cops-muted",
            "Feeds with the same repeat interval share a digest — events wait for the slowest matching feed."),
          div(class = "cops-notify-feed-grid", rule_items))),
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Recipient Groups"),
        div(class = "cops-ds-card-body", group_items))),
    div(class = "cops-notify-savebar",
      cops_action_button("cfg_notify_save", "Save notification settings",
                   class = "cops-ds-btn cops-ds-btn-primary"),
      div(class = "cops-notify-save-result", role = "status",
          `aria-live` = "polite",
          if (!is.null(saved)) saved)))
}

# --- Shell --------------------------------------------------------------------
cops_notify_config_ui <- function() {
  div(class = "cops-config-workspace cops-notify-shell",
    div(class = "cops-config-titlebar cops-notify-titlebar",
      div(
        div(class = "cops-config-eyebrow", "Configuration · Notifications"),
        h4("Notification Center"),
        p(class = "cops-muted",
          "Notification service, delivery queue, rules, templates, and routing.")
      )
    ),
    tabsetPanel(id = "notify_section", type = "pills",
      tabPanel("Overview", value = "overview",
        uiOutput("notify_overview_panel")),
      tabPanel("Rules", value = "rules",
        tabsetPanel(id = "rule_section", type = "tabs",
          tabPanel("Rule Catalog", value = "rule_catalog", cops_rule_list_ui()),
          tabPanel("Custom Rules", value = "custom_rules", cops_custom_rules_ui()))),
      tabPanel("Deliveries", value = "deliveries",
        cops_notify_delivery_filterbar(),
        uiOutput("notify_deliveries_panel")),
      tabPanel("Templates", value = "templates",
        uiOutput("notify_templates_panel")),
      tabPanel("Settings & Routing", value = "settings",
        uiOutput("notify_settings_panel"))))
}

# --- Server ---------------------------------------------------------------
cops_notify_config_server <- function(input, output, session, notify_trigger,
                                      authenticated, session_user, session_token,
                                      authorized) {

  # Phase B draft model: edits inside the Settings & Routing panel stage
  # drafts (data-cops-draft-scope on the panel root); the pending bar's
  # Apply reviews the diff, then fires the EXISTING save button — this
  # registration is the only wiring the draft layer needs.
  cops_draft_register_apply(session, "comms-routing",
                            input = "cfg_notify_save",
                            source = "settings file (notifications)")

  if (is.null(session$userData$notify_save_state)) {
    session$userData$notify_save_state <-
      reactiveVal(list(ok = NULL, errors = list(), detail = character(0)))
  }
  notify_save_state <- session$userData$notify_save_state

  deliveries_offset <- reactiveVal(0L)
  deliveries_total <- reactiveVal(0L)
  notify_delivery_search_debounced <- debounce(
    reactive(cops_or_dash(input$notify_delivery_search, "")), 400)

  # Any filter or page-size change restarts pagination at the first page.
  observeEvent(list(input$notify_delivery_status,
                    input$notify_delivery_template,
                    input$notify_delivery_range,
                    input$notify_delivery_page_size,
                    notify_delivery_search_debounced()), {
    deliveries_offset(0L)
  }, ignoreInit = TRUE)

  output$notify_overview_panel <- renderUI({
    # Phase B state kit — the panel previously rendered literally blank
    # when a silent req() gate was unmet; every gate now says why.
    if (!isTRUE(authorized("notifications:view"))) {
      return(cops_state_noperm("Notification overview"))
    }
    if (!identical(input$config_tabs, "Notifications") ||
        !identical(input$notify_section, "overview")) {
      return(cops_state_loading("Notification overview",
        "Waiting for the Overview tab to activate…"))
    }
    input$notify_overview_retry   # retry button dependency
    notify_trigger()
    tryCatch({
      mail <- cops_discover_mail()
      worker <- cops_notify_worker_status_read()
      db_error <- ""
      snapshot <- tryCatch(
        cops_notify_ui_snapshot(include_recent = TRUE, limit = 8L),
        error = function(e) {
          db_error <<- conditionMessage(e)
          list(counts = cops_notify_empty_counts(), recent = data.frame())
        })
      cops_notify_overview_panel(snapshot, mail, worker, db_error,
        can_test = isTRUE(authorized("notifications:test")),
        can_manage = isTRUE(authorized("notifications:manage")))
    }, error = function(e) {
      cops_state_error("Notification overview",
        detail = "The notification snapshot could not be assembled — worker, transport, and delivery state are unknown, not healthy.",
        retry_input = "notify_overview_retry",
        raw = conditionMessage(e))
    })
  })

  output$notify_deliveries_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "deliveries"))
    notify_trigger()
    input$notify_delivery_refresh
    filters <- list(
      status = cops_or_dash(input$notify_delivery_status, "ALL"),
      template = cops_or_dash(input$notify_delivery_template, "ALL"),
      search = notify_delivery_search_debounced(),
      range = cops_or_dash(input$notify_delivery_range, "all"))
    page_size <- suppressWarnings(as.integer(input$notify_delivery_page_size)[1])
    if (is.na(page_size) || !page_size %in% COPS_NOTIFY_DELIVERY_PAGE_SIZES) {
      page_size <- 25L
    }
    off <- deliveries_offset()
    result <- tryCatch({
      tpl <- cops_notify_outbox_templates()
      page <- cops_notify_outbox_page(filters, page_size, off)
      # An out-of-range offset (rows removed since the page was rendered)
      # refetches the last page rather than showing an empty table.
      if (nrow(page$rows) == 0L && page$total > 0L && off > 0L) {
        off <- max(0L, floor((page$total - 1L) / page_size) * page_size)
        deliveries_offset(off)
        page <- cops_notify_outbox_page(filters, page_size, off)
      }
      deliveries_total(page$total)
      list(templates = tpl, page = page, error = NULL)
    }, error = function(e) {
      list(templates = character(0), page = list(rows = data.frame(), total = 0L),
           error = conditionMessage(e))
    })
    if (!is.null(result$error)) {
      return(div(class = "cops-banner cops-banner-warn", result$error))
    }
    cops_notify_delivery_panel(result$page$rows, result$page$total, off,
      page_size, filters, result$templates,
      can_manage = isTRUE(authorized("notifications:manage")))
  })

  observeEvent(input$notify_delivery_prev, {
    req(authorized("notifications:view"))
    page_size <- suppressWarnings(as.integer(input$notify_delivery_page_size)[1])
    if (is.na(page_size)) page_size <- 25L
    deliveries_offset(max(0L, deliveries_offset() - page_size))
  }, ignoreInit = TRUE)

  observeEvent(input$notify_delivery_next, {
    req(authorized("notifications:view"))
    page_size <- suppressWarnings(as.integer(input$notify_delivery_page_size)[1])
    if (is.na(page_size)) page_size <- 25L
    max_off <- max(0L, deliveries_total() - page_size)
    deliveries_offset(min(deliveries_offset() + page_size, max_off))
  }, ignoreInit = TRUE)

  observeEvent(input$notify_delivery_open, {
    req(authorized("notifications:view"))
    mid <- cops_notify_js_id(input$notify_delivery_open)
    req(nzchar(mid))
    info <- tryCatch(cops_notify_outbox_message(mid), error = function(e) NULL)
    req(!is.null(info) && !is.null(info$row))
    row <- as.list(info$row[1, , drop = FALSE])
    attempts <- info$attempts
    can_manage <- isTRUE(authorized("notifications:manage"))
    showModal(modalDialog(
      title = paste("Delivery", row$message_id),
      size = "l", easyClose = TRUE,
      cops_ds_dl(
        cops_ds_kv("Queued", cops_notify_ui_time(row$created_at)),
        cops_ds_kv("Recipient", cops_admin_mask_recipient(row$recipient)),
        cops_ds_kv("Subject", row$subject),
        cops_ds_kv("Type", cops_notify_feed_label(row$template)),
        cops_ds_kv("Status", cops_notify_status_pill(row$status))),
      tags$details(class = "cops-audit-tech",
        tags$summary("Technical details"),
        cops_ds_dl(
          cops_ds_kv("Full recipient", row$recipient),
          cops_ds_kv("Message ID", row$message_id),
          cops_ds_kv("Transport", cops_display_label(cops_or_dash(row$transport, "—"))),
          cops_ds_kv("Transport ID", cops_or_dash(row$transport_id, "—")))),
      h5("Delivery attempts"),
      if (nrow(attempts) == 0) {
        div(class = "cops-muted", "No attempts recorded yet.")
      } else {
        tags$table(class = "table cops-table",
          tags$caption(sprintf("Delivery attempts for %s", row$message_id)),
          tags$thead(tags$tr(
            tags$th(scope = "col", "Attempted"), tags$th(scope = "col", "Status"),
            tags$th(scope = "col", "Transport"), tags$th(scope = "col", "Error"))),
          tags$tbody(lapply(seq_len(nrow(attempts)), function(i) {
            a <- attempts[i, ]
            tags$tr(
              tags$td(cops_notify_ui_time(a$attempted_at)),
              tags$td(cops_display_label(cops_or_dash(a$status, "—"))),
              tags$td(cops_display_label(cops_or_dash(a$transport, "—"))),
              tags$td(cops_or_dash(a$error_summary, "—")))
            })))
      },
      if (can_manage) {
        tagList(
          h5("Rendered message"),
          radioButtons("notify_msg_mode", "Message view",
            choices = c("HTML" = "html", "Plain text" = "text"),
            selected = "html", inline = TRUE),
          conditionalPanel("input.notify_msg_mode !== 'text'",
            tags$iframe(class = "cops-notify-template-frame",
              `aria-label` = "Rendered message HTML",
              sandbox = "allow-same-origin",
              srcdoc = cops_or_dash(row$body_html, ""),
              style = "width:100%;min-height:420px;")),
          conditionalPanel("input.notify_msg_mode === 'text'",
            tags$pre(class = "cops-notify-template-text",
                     cops_or_dash(row$body_text, ""))))
      } else {
        div(class = "cops-muted",
            "Rendered message content requires notifications:manage.")
      }))
  }, ignoreInit = TRUE)

  observeEvent(input$notify_event_open, {
    req(authorized("notifications:view"))
    eid <- cops_notify_js_id(input$notify_event_open)
    req(nzchar(eid))
    ev <- tryCatch(cops_notify_event_lookup(eid), error = function(e) NULL)
    showModal(modalDialog(
      title = "Related incident", easyClose = TRUE,
      if (is.null(ev)) {
        div(class = "cops-muted", "No incident record found for this event id.")
      } else {
        tagList(
          cops_ds_dl(
            cops_ds_kv("Event", ev$event_id),
            cops_ds_kv("Type", cops_or_dash(ev$event_type, "—")),
            cops_ds_kv("Severity", cops_display_label(cops_or_dash(ev$severity, "—"))),
            cops_ds_kv("Status", cops_or_dash(ev$status, "—")),
            cops_ds_kv("Node", cops_or_dash(ev$hostname, "—")),
            cops_ds_kv("First seen", cops_notify_ui_time(ev$first_seen)),
            cops_ds_kv("Last seen", cops_notify_ui_time(ev$last_seen)),
            cops_ds_kv("Resolved", cops_notify_ui_time(ev$resolved_at)),
            cops_ds_kv("Occurrences", as.character(ev$occurrence_count %||% 1L))),
          p(cops_or_dash(ev$summary, "")))
      }))
  }, ignoreInit = TRUE)

  notify_retry_staged <- reactiveVal(NULL)
  observeEvent(input$notify_delivery_retry, {
    req(authorized("notifications:manage"))
    mid <- cops_notify_js_id(input$notify_delivery_retry)
    req(nzchar(mid))
    nonce <- cops_confirm_new_nonce()
    notify_retry_staged(list(id = mid, nonce = nonce))
    cops_browser_confirm(session, title = "Retry failed delivery",
      message = sprintf("Requeue message %s for another delivery attempt?", mid),
      confirm_label = "Retry", severity = "warning",
      confirm_id = "notify_retry_confirm",
      cancel_id = "notify_retry_cancel",
      request_id = nonce)
  }, ignoreInit = TRUE)

  observeEvent(input$notify_retry_cancel, {
    notify_retry_staged(NULL)
  }, ignoreInit = TRUE)

  observeEvent(input$notify_retry_confirm, {
    staged <- notify_retry_staged()
    req(staged)
    if (!cops_confirm_ok(input$notify_retry_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    cops_confirm_dismiss(session)
    notify_retry_staged(NULL)
    req(authorized("notifications:manage"))
    ok <- tryCatch(cops_notify_outbox_retry(staged$id), error = function(e) FALSE)
    showNotification(
      if (ok) sprintf("Message %s queued for retry", staged$id)
      else sprintf("No failed message matched %s", staged$id),
      type = if (ok) "message" else "warning", duration = 4)
    cops_audit_log("notification_retry", target = staged$id,
                   result = if (ok) "success" else "no_match",
                   actor = cops_or_dash(session_user(), "operator"))
    if (ok) notify_trigger(isolate(notify_trigger()) + 1L)
  }, ignoreInit = TRUE)

  output$notify_settings_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "settings"))
    notify_trigger()
    if (!isTRUE(authorized("notifications:manage"))) return(
      div(class = "cops-banner cops-banner-warn",
          "Notification settings are read-only for your role."))
    st <- notify_save_state()
    saved <- NULL
    if (isTRUE(st$ok) && length(st$detail)) {
      saved <- div(class = "cops-banner cops-banner-ok",
        paste("Saved:", paste(st$detail, collapse = "; ")))
    } else if (identical(st$ok, FALSE)) {
      saved <- div(class = "cops-banner cops-banner-warn",
        if (length(st$errors)) {
          tagList("Settings not saved — fix the recipient errors below: ",
            tags$ul(lapply(names(st$errors), function(g)
              tags$li(paste0(g, ": ", paste(st$errors[[g]], collapse = "; "))))))
        } else {
          paste("Settings not saved:", paste(st$detail, collapse = "; "))
        })
    }
    cops_notify_settings_panel(errors = if (identical(st$ok, FALSE)) st$errors else list(),
                               saved = saved)
  })

  output$notify_templates_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "templates"))
    cops_notify_templates_panel(
      can_test = isTRUE(authorized("notifications:test")),
      selected = isolate(input$notify_template_choice))
  })

  output$notify_template_preview <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "templates"))
    notify_trigger()
    template <- cops_or_dash(input$notify_template_choice, "daily_digest")
    if (!template %in% names(COPS_NOTIFICATION_TEMPLATES)) {
      return(div(class = "cops-muted", "Select a template to preview."))
    }
    samples <- tryCatch(cops_notify_template_samples(), error = function(e) list())
    rendered <- tryCatch(
      cops_notification_render(template, samples[[template]] %||% list()),
      error = function(e) NULL)
    if (is.null(rendered)) {
      return(div(class = "cops-banner cops-banner-warn",
                 "Template failed to render with the sample data."))
    }
    cops_notify_template_preview(template, rendered)
  })

  template_test_staged <- reactiveVal(NULL)
  observeEvent(input$notify_template_test, {
    req(authorized("notifications:test"))
    template <- cops_or_dash(input$notify_template_choice, "daily_digest")
    nonce <- cops_confirm_new_nonce()
    template_test_staged(list(template = template, nonce = nonce))
    subject <- tryCatch({
      samples <- cops_notify_template_samples()
      cops_or_dash(
        cops_notification_render(template,
                                 samples[[template]] %||% list())$subject,
        "(rendered at send)")
    }, error = function(e) "(rendered at send)")
    cops_browser_confirm(session, title = "Send test email — real mail",
      message = paste0(
        "This sends a real email through the configured transport to the ",
        "pinned test recipient. It is not a preview."),
      confirm_label = "Send real test email", severity = "warning",
      confirm_id = "notify_template_test_confirm",
      cancel_id = "notify_template_test_cancel",
      details = list(Template = cops_notify_feed_label(template),
                     Recipient = cops_notify_test_recipient(),
                     Subject = subject),
      request_id = nonce)
  }, ignoreInit = TRUE)

  observeEvent(input$notify_template_test_cancel, {
    template_test_staged(NULL)
  }, ignoreInit = TRUE)

  observeEvent(input$notify_template_test_confirm, {
    staged <- template_test_staged()
    req(staged)
    if (!cops_confirm_ok(input$notify_template_test_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    cops_confirm_dismiss(session)
    template_test_staged(NULL)
    req(authorized("notifications:test"))
    result <- tryCatch(cops_notify_send_test(template = staged$template),
      error = function(error) {
        showNotification(conditionMessage(error), type = "error", duration = 7)
        NULL
      })
    if (is.null(result)) return()
    label <- if (identical(result$status, "SENT")) "accepted by local sendmail"
             else tolower(result$status)
    showNotification(sprintf("Test email %s for %s", label, result$recipient),
      type = if (identical(result$status, "SENT")) "message" else "warning",
      duration = 5)
    notify_trigger(isolate(notify_trigger()) + 1L)
  }, ignoreInit = TRUE)

  outputOptions(output, "notify_overview_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_deliveries_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_settings_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_templates_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_template_preview", suspendWhenHidden = TRUE)
}
