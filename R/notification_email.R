# R/notification_email.R — one structured email pipeline
#
# Every mail is described by a cops_email_message and rendered by
# cops_email_render into branded HTML + genuine plain text.  Severity
# tones are defined once here; parallel per-producer renderers are
# retired.

COPS_EMAIL_TONES <- list(
  info        = list(label = "INFO",         color = "#1d4ed8", bg = "#eff6ff", border = "#bfdbfe", glyph = "i"),
  warning     = list(label = "WARNING",      color = "#b45309", bg = "#fffbeb", border = "#fde68a", glyph = "!"),
  high        = list(label = "HIGH",         color = "#c2410c", bg = "#fff7ed", border = "#fed7aa", glyph = "!!"),
  critical    = list(label = "CRITICAL",     color = "#b91c1c", bg = "#fef2f2", border = "#fecaca", glyph = "!!!"),
  recovered   = list(label = "RECOVERED",    color = "#15803d", bg = "#f0fdf4", border = "#bbf7d0", glyph = "OK"),
  maintenance = list(label = "MAINTENANCE",  color = "#6d28d9", bg = "#f5f3ff", border = "#ddd6fe", glyph = "M"),
  security    = list(label = "SECURITY",     color = "#334155", bg = "#f8fafc", border = "#cbd5e1", glyph = "S", pattern = TRUE),
  data_quality = list(label = "DATA QUALITY", color = "#475569", bg = "#f8fafc", border = "#cbd5e1", glyph = "?")
)

# Feed display names used by digest titles and the outbox subject line.
COPS_NOTIFY_FEED_LABELS <- c(
  critical_alerts = "Critical Alerts", high_alerts = "High Alerts",
  warning_digest = "Warnings", recovery_alerts = "Recoveries",
  sel_alert = "Hardware Alert · SEL", sel_alerts = "Hardware Alerts · SEL (legacy)",
  slurm_alerts = "Slurm Alerts",
  slurm_activity = "Slurm Activity", maintenance_actions = "Maintenance Actions",
  power_actions = "Power Actions", hardware_alerts = "Hardware Alerts",
  security_alerts = "Security Alerts", collection_alerts = "Collection Alerts",
  audit_alerts = "Audit Alerts", workload_alerts = "Workload Alerts",
  daily_digest = "Daily Digest", weekly_report = "Weekly Report")

# severity/status/tone string -> COPS_EMAIL_TONES key.
cops_email_tone <- function(x) {
  v <- toupper(cops_or_dash(x, ""))
  if (v %in% c("CRITICAL")) return("critical")
  if (v %in% c("HIGH")) return("high")
  if (v %in% c("WARNING", "WARN")) return("warning")
  if (v %in% c("RECOVERED", "RECOVERY", "RESOLVED", "HEALTHY")) return("recovered")
  if (v %in% c("MAINT", "MAINTENANCE")) return("maintenance")
  if (v %in% c("AUTH", "SECURITY", "AUDIT")) return("security")
  if (v %in% c("DATA_QUALITY", "DATA QUALITY", "UNKNOWN")) return("data_quality")
  "info"
}

#' The one message contract every mail is built from.
cops_email_message <- function(kind, title, tone, summary,
                               eyebrow = NULL, meta = list(), sections = list(),
                               action = NULL, link = NULL, identifier = NULL,
                               preheader = NULL, footnote = NULL, subject = NULL) {
  list(kind = kind, title = cops_or_dash(title, ""), tone = cops_email_tone(tone),
       summary = cops_or_dash(summary, ""), eyebrow = cops_or_dash(eyebrow, ""),
       meta = meta %||% list(), sections = sections %||% list(),
       action = cops_or_dash(action, ""), link = link,
       identifier = cops_or_dash(identifier, ""),
       preheader = cops_or_dash(preheader, summary),
       footnote = cops_or_dash(footnote, ""),
       subject = subject)
}

cops_email_section <- function(title, body = NULL, kv = NULL, table = NULL,
                               bullets = NULL, mono = FALSE, tone = NULL,
                               tiles = NULL, events = NULL) {
  list(title = cops_or_dash(title, ""), body = body, kv = kv,
       table = table, bullets = bullets, mono = isTRUE(mono), tone = tone,
       tiles = tiles, events = events)
}

cops_email_transport_footnote <- "Accepted by local sendmail — not a delivery confirmation"

# ---------------------------------------------------------------------------
# Rendering helpers
# ---------------------------------------------------------------------------

cops_email_link <- function(url = NULL, label = "Open in COPS") {
  if (is.null(url) || !nzchar(as.character(url)[1L])) {
    url <- cops_public_url()
  }
  url <- as.character(url)[1L]
  # Only absolute https dashboard links may leave in mail.
  if (!startsWith(url, "https://")) return(NULL)
  list(label = cops_or_dash(label, "Open in COPS"), url = url)
}

#' Display a value in mail: POSIXct/ISO input goes through the display zone.
cops_email_time <- function(x) {
  if (inherits(x, "POSIXt")) return(cops_notify_fmt(x, "datetime"))
  v <- cops_or_dash(x, "")
  if (!nzchar(v)) return("")
  parsed <- cops_notify_parse_time(v)
  if (!is.na(parsed)) cops_notify_fmt(parsed, "datetime") else v
}

#' Event metadata may arrive as a list (live event) or a JSON string (DB row).
cops_email_metadata_of <- function(data) {
  md <- data$metadata
  if (is.list(md)) return(md)
  tryCatch(jsonlite::fromJSON(cops_or_dash(md, ""), simplifyVector = FALSE),
           error = function(e) list())
}

# Drop NULL/empty/dash placeholders from a named kv list.
cops_email_kv_clean <- function(kv) {
  keep <- vapply(kv, function(v) {
    if (is.null(v) || length(v) == 0L) return(FALSE)
    v <- as.character(v)[1L]
    !is.na(v) && nzchar(v) && !v %in% c("-", "—", "NA")
  }, logical(1))
  kv[keep]
}

# Break long separator-joined tokens so narrow cells never overlap.
cops_email_breakable <- function(x) {
  gsub("([_/:.-])", "\\1&#8203;", cops_escape_html(as.character(x)), perl = TRUE)
}

#' One display rule for every table/kv/tile cell: real values keep their
#' text (0 stays "0", FALSE stays "FALSE"), missing values collapse to a
#' single em dash — never a bare "NA"/"NaN"/"NULL"/"Inf" leak.
cops_email_cell <- function(v) {
  if (is.null(v) || length(v) == 0L) return("—")
  if (length(v) > 1L) {
    v <- v[!is.na(v)]
    if (!length(v)) return("—")
    v <- paste(v, collapse = " ")
  }
  if (is.na(v[1L])) return("—")
  if (is.numeric(v) && !is.finite(v[1L])) return("—")
  v <- as.character(v)
  if (!nzchar(v) || v %in% c("NA", "NaN", "NULL", "Inf", "-Inf")) "—" else v
}

#' Column widths that always total 100%.  Semantic classes get sensible
#' shares — descriptions widest, hosts/timestamps medium, status small —
#' instead of equal slices that starve the text column.
cops_email_col_widths <- function(labels) {
  n <- length(labels)
  if (!n) return(character(0))
  if (n == 1L) return("100%")
  low <- tolower(labels)
  low[is.na(low)] <- ""
  w <- vapply(low, function(l) {
    if (grepl("summary|event|description|detail|reason|message|output|note|action", l)) return(4.0)
    if (grepl("host|node|asset|target", l)) return(2.6)
    if (grepl("time|date|seen|stamp|detected|observed|at$", l)) return(2.2)
    if (grepl("severity|state|status|result|tone", l)) return(1.4)
    if (grepl("value|count|metric|total|num|#|id$", l)) return(1.8)
    2.4
  }, numeric(1))
  pct <- floor(w / sum(w) * 1000L) / 10L  # one decimal place
  # Largest-remainder pass so the total is exactly 100.0.
  drift <- round(100 - sum(pct), 1)
  if (abs(drift) >= 0.1) pct[which.max(pct)] <- pct[which.max(pct)] + drift
  paste0(format(pct, nsmall = 1, trim = TRUE), "%")
}

#' Explicit in-cell label: the wrapper shows it on mobile only — works in
#' clients that support media queries but not generated content (attr()),
#' and stays invisible where neither applies.
cops_email_cell_label <- function(label) {
  paste0("<span class=\"cops-cell-label\" aria-hidden=\"true\">",
         cops_escape_html(label), "</span>")
}

#' severity/status/result cell text -> tone key for pill display.  Status
#' vocabulary beyond severities maps conservatively: failures to critical,
#' open/pending work to warning, healthy/done to recovered; everything
#' else falls through the severity mapper then a neutral info pill.
cops_email_badge_tone <- function(v) {
  s <- toupper(trimws(cops_or_dash(v, "")))
  if (!nzchar(s) || s %in% c("—", "-", "NA", "N/A")) return("data_quality")
  if (s %in% c("FAILED", "FAIL", "DOWN", "FATAL", "ERROR", "OFFLINE",
              "UNREACHABLE", "DENIED")) return("critical")
  if (s %in% c("OPEN", "TRIGGERED", "PENDING", "QUEUED", "DEGRADED",
              "STALE", "SYNC", "ACKNOWLEDGED")) return("warning")
  if (s %in% c("OK", "SUCCESS", "PASSED", "HEALTHY", "COMPLETE",
              "COMPLETED", "DONE", "ENABLED", "CONFIGURED", "REACHABLE",
              "LIVE", "ONLINE", "IDLE", "VERIFIED")) return("recovered")
  cops_email_tone(s)
}

#' One status pill for every table/kv surface: severity-colored span with
#' the tone palette — identical chrome in events, digest and rule tables.
cops_email_badge <- function(label, tone_key = NULL) {
  label <- cops_email_cell(label)
  key <- tone_key %||% cops_email_badge_tone(label)
  t <- COPS_EMAIL_TONES[[key]] %||% COPS_EMAIL_TONES$info
  paste0("<span style=\"display:inline-block;padding:2px 8px;",
    "border-radius:999px;background:", t$bg, ";color:", t$color,
    ";border:1px solid ", t$border, ";font-size:10px;font-weight:700;",
    "letter-spacing:.05em;white-space:nowrap\">",
    cops_escape_html(toupper(if (identical(label, "—")) "?" else label)), "</span>")
}

#' Color-coded notable-events table: severity renders as a tone badge,
#' node as a bold mono cell, event as wrapped text — same chrome as
#' cops_email_table_html so digest tables read as one system.
cops_email_events_html <- function(events_df, rows_limit = 40L) {
  if (is.null(events_df) || !is.data.frame(events_df) ||
      !nrow(events_df)) return(list(html = "", omitted = 0L))
  omitted <- max(0L, nrow(events_df) - rows_limit)
  if (omitted > 0L) events_df <- utils::head(events_df, rows_limit)
  sev_badge <- cops_email_badge
  th <- paste0("<th scope=\"col\" width=\"18%\" style=\"padding:8px 6px;",
    "text-align:left;background:#e2e8f0;font-size:9px;text-transform:uppercase;",
    "color:#475569\">Severity</th>",
    "<th scope=\"col\" width=\"24%\" style=\"padding:8px 6px;text-align:left;",
    "background:#e2e8f0;font-size:9px;text-transform:uppercase;color:#475569\">Node</th>",
    "<th scope=\"col\" width=\"58%\" style=\"padding:8px 6px;text-align:left;",
    "background:#e2e8f0;font-size:9px;text-transform:uppercase;color:#475569\">Event</th>")
  rows <- vapply(seq_len(nrow(events_df)), function(i) {
    bg <- if (i %% 2L == 0L) "#f8fafc" else "#ffffff"
    cell <- function(label, content) paste0(
      "<td data-label=\"", label, "\" style=\"padding:9px 6px;",
      "border-bottom:1px solid #e2e8f0;white-space:normal;",
      "overflow-wrap:anywhere;word-break:break-word;\">",
      cops_email_cell_label(label), content, "</td>")
    paste0("<tr style=\"background:", bg, "\">",
      cell("Severity", sev_badge(events_df$severity[i])),
      cell("Node", paste0("<span class=\"cops-cell-value\" style=\"font-weight:700;",
                  "color:#0f172a;font-family:Consolas,'Liberation Mono',Menlo,",
                  "monospace;font-size:12px\">",
                  cops_email_breakable(cops_email_cell(events_df$node[i])),
                  "</span>")),
      cell("Event", paste0("<span class=\"cops-cell-value\" style=\"color:#334155\">",
                  cops_email_breakable(cops_email_cell(events_df$event[i])),
                  "</span>")),
      "</tr>")
  }, "")
  list(html = paste0(
    "<div style=\"overflow-x:auto\"><table class=\"cops-table\" role=\"table\"",
    " width=\"100%\" cellpadding=\"0\" cellspacing=\"0\"",
    " style=\"width:100%;table-layout:fixed;border-collapse:separate;",
    "border-spacing:0;border:1px solid #cbd5e1;border-radius:8px;",
    "overflow:hidden;font-size:12px\"><thead><tr>", th,
    "</tr></thead><tbody>", paste(rows, collapse = ""),
    "</tbody></table></div>"), omitted = omitted)
}

#' A data table: th scope="col", zebra rows, data-label cells (the wrapper's
#' mobile CSS stacks .cops-table rows), capped at rows_limit.
cops_email_table_html <- function(df, rows_limit = 40L) {
  if (is.null(df) || !is.data.frame(df) || !ncol(df)) return(list(html = "", omitted = 0L))
  omitted <- max(0L, nrow(df) - rows_limit)
  if (omitted > 0L) df <- utils::head(df, rows_limit)
  n <- ncol(df)
  labels <- names(df)
  # Widths come from the semantic classifier and always total 100% —
  # table-layout:fixed honors them in every mail client.
  widths <- cops_email_col_widths(labels)
  ths <- paste0("<th scope=\"col\" width=\"", widths,
    "\" style=\"padding:8px 6px;text-align:left;background:#e2e8f0;font-size:9px;",
    "text-transform:uppercase;color:#475569;white-space:normal;overflow-wrap:anywhere;word-break:break-word\">",
    vapply(labels, cops_escape_html, ""), "</th>", collapse = "")
  rows <- vapply(seq_len(nrow(df)), function(i) {
    bg <- if (i %% 2L == 0L) "#f8fafc" else "#ffffff"
    cells <- paste0(vapply(seq_len(n), function(j) {
      v <- cops_email_cell(df[i, j, drop = TRUE])
      lcol <- tolower(labels[j])
      is_host <- lcol %in% c("hostname", "node", "host")
      # severity/state/status/result columns render as tone badges; host
      # columns get the same bold-mono identity the events table uses.
      is_badge <- grepl("severity|state|status|result|tone", lcol)
      content <- if (is_badge && !identical(v, "—")) {
        cops_email_badge(v)
      } else if (is_host) {
        paste0("<span class=\"cops-cell-value\" style=\"font-weight:700;",
          "color:#0f172a;font-family:Consolas,'Liberation Mono',Menlo,",
          "monospace;font-size:12px\">", cops_email_breakable(v), "</span>")
      } else {
        paste0("<span class=\"cops-cell-value\">", cops_email_breakable(v), "</span>")
      }
      paste0("<td data-label=\"", cops_escape_html(labels[j]),
        "\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;",
        "white-space:normal;overflow-wrap:anywhere;word-break:break-word;",
        if (is_host) "font-weight:700;color:#0f172a" else "color:#334155",
        "\">", cops_email_cell_label(labels[j]), content, "</td>")
    }, ""), collapse = "")
    paste0("<tr style=\"background:", bg, "\">", cells, "</tr>")
  }, "")
  list(html = paste0(
    "<div style=\"overflow-x:auto\"><table class=\"cops-table\" role=\"table\" width=\"100%\"",
    " cellpadding=\"0\" cellspacing=\"0\" style=\"width:100%;table-layout:fixed;",
    "border-collapse:separate;border-spacing:0;border:1px solid #cbd5e1;border-radius:8px;",
    "overflow:hidden;font-size:12px\"><thead><tr>", ths, "</tr></thead><tbody>",
    paste(rows, collapse = ""), "</tbody></table></div>"), omitted = omitted)
}

#' Stat tiles (cops-summary 2-col stack on mobile, one row on desktop).
#' `tiles` is a list of list(label=, value=, color=, bg=, border=).
cops_email_tiles_html <- function(tiles) {
  if (!length(tiles)) return("")
  paste0("<table class=\"cops-summary\" role=\"presentation\" width=\"100%\"",
    " cellpadding=\"0\" cellspacing=\"0\" style=\"width:100%;border-collapse:collapse;margin-bottom:18px\"><tr>",
    paste0(vapply(tiles, function(t) paste0(
      "<td style=\"padding:10px 12px;background:", cops_or_dash(t$bg, "#f8fafc"),
      ";border:1px solid ", cops_or_dash(t$border, "#e2e8f0"),
      "\"><div style=\"font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:.08em\">",
      cops_escape_html(cops_or_dash(t$label, "")), "</div><div style=\"margin-top:4px;font-weight:700;",
      if (nzchar(cops_or_dash(t$color, ""))) paste0("font-size:18px;color:", t$color) else "",
      "\">", cops_email_breakable(cops_email_cell(cops_or_dash(t$value, "—"))), "</div></td>"), ""), collapse = ""),
    "</tr></table>")
}

#' Key/value pairs are a definition list, not a data table — own class so
#' mobile styles stack label-above-value instead of pretending columns.
cops_email_kv_html <- function(kv) {
  kv <- cops_email_kv_clean(kv)
  if (!length(kv)) return("")
  paste0("<table class=\"cops-kv\" role=\"table\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\"",
    " style=\"width:100%;border-collapse:separate;border-spacing:0;border:1px solid #cbd5e1;",
    "border-radius:8px;overflow:hidden;font-size:12px\"><tbody>",
    paste0(vapply(seq_along(kv), function(i) {
      bg <- if (i %% 2L == 0L) "#ffffff" else "#f8fafc"
      paste0("<tr style=\"background:", bg, "\">",
        "<td class=\"cops-kv-key\" width=\"34%\" style=\"padding:8px 10px;border-bottom:1px solid #e2e8f0;",
        "font-weight:700;color:#475569;width:34%;overflow-wrap:anywhere;vertical-align:top\">",
        "<span class=\"cops-cell-value\">", cops_escape_html(names(kv)[i]), "</span></td>",
        "<td class=\"cops-kv-val\" style=\"padding:8px 10px;border-bottom:1px solid #e2e8f0;color:#0f172a;",
        "overflow-wrap:anywhere;word-break:break-word;vertical-align:top\">",
        "<span class=\"cops-cell-value\">",
        cops_email_breakable(cops_email_cell(kv[[i]])), "</span></td></tr>")
    }, ""), collapse = ""), "</tbody></table>")
}

cops_email_section_html <- function(sec, link) {
  tone <- if (!is.null(sec$tone)) COPS_EMAIL_TONES[[cops_email_tone(sec$tone)]] else NULL
  # Sections are single-cell tables, not divs: mail clients that ignore
  # padding/borders on divs still fence the content correctly.
  parts <- paste0(
    "<table class=\"email-section\" role=\"presentation\" width=\"100%\"",
    " cellpadding=\"0\" cellspacing=\"0\" border=\"0\"",
    " style=\"width:100%;border-collapse:separate;border-spacing:0;margin:16px 0\"><tr>",
    "<td style=\"background:#f8fafc;border:1px solid #dbe3ee;",
    "border-radius:8px;padding:16px 18px;",
    if (!is.null(tone)) paste0("border-left:4px solid ", tone$color, ";") else "", "\">",
    if (nzchar(sec$title)) paste0(
      "<h2 style=\"margin:0 0 10px;font-size:11px;font-weight:700;color:#64748b;",
      "text-transform:uppercase;letter-spacing:.08em\">", cops_escape_html(sec$title), "</h2>") else "")
  # A mono body renders once — as the pre block below — never twice.
  if (!isTRUE(sec$mono) && !is.null(sec$body) && nzchar(cops_or_dash(sec$body, ""))) {
    parts <- paste0(parts, "<p class=\"email-p\" style=\"margin:0 0 10px;color:#334155;",
      "line-height:1.6;white-space:pre-wrap;overflow-wrap:anywhere\">",
      cops_escape_html(as.character(sec$body)), "</p>")
  }
  if (!is.null(sec$kv)) parts <- paste0(parts, cops_email_kv_html(sec$kv))
  if (!is.null(sec$tiles)) parts <- paste0(parts, cops_email_tiles_html(sec$tiles))
  if (!is.null(sec$bullets) && length(sec$bullets)) {
    parts <- paste0(parts,
      "<ul class=\"email-list\" style=\"margin:0;color:#334155;line-height:1.6;padding-left:18px\">",
      paste0("<li style=\"margin-bottom:6px;overflow-wrap:anywhere;white-space:pre-wrap\">",
        vapply(sec$bullets, cops_escape_html, ""), "</li>", collapse = ""), "</ul>")
  }
  if (isTRUE(sec$mono) && !is.null(sec$body)) {
    parts <- paste0(parts,
      "<pre style=\"background:#0f172a;color:#e2e8f0;padding:14px 16px;border-radius:8px;",
      "overflow-x:auto;font-size:12px;line-height:1.5;white-space:pre-wrap;overflow-wrap:anywhere\">",
      cops_escape_html(as.character(sec$body)), "</pre>")
  }
  # Events and plain data tables share one omitted-row pathway so the
  # "… and N more — open COPS" route works identically for both.
  tbl <- NULL
  if (is.data.frame(sec$events) && nrow(sec$events) > 0L) {
    tbl <- cops_email_events_html(sec$events)
  } else if (!is.null(sec$table) && is.data.frame(sec$table) && ncol(sec$table)) {
    tbl <- cops_email_table_html(sec$table)
  }
  if (!is.null(tbl)) {
    parts <- paste0(parts, tbl$html)
  }
  omitted <- (if (!is.null(tbl)) tbl$omitted else 0L) +
    as.integer(cops_or_dash(sec$omitted, 0L))
  if (omitted > 0L) {
    parts <- paste0(parts,
      "<div style=\"margin-top:10px;font-size:11px;color:#92400e\">… and ", omitted,
      " more — ", if (!is.null(link)) paste0("<a href=\"", cops_escape_html(link$url),
        "\" style=\"color:#1d4ed8\">open COPS</a>") else "open COPS", ".</div>")
  }
  paste0(parts, "</td></tr></table>")
}

# ---------------------------------------------------------------------------
# HTML / text renderers
# ---------------------------------------------------------------------------

cops_email_render_html <- function(msg, max_width = 680L) {
  tone <- COPS_EMAIL_TONES[[msg$tone]] %||% COPS_EMAIL_TONES$info
  badge <- paste0("<span style=\"display:inline-block;padding:3px 9px;border-radius:999px;",
    "background:", tone$color, ";color:#ffffff;font-size:10px;font-weight:700;",
    "letter-spacing:.08em;vertical-align:middle\">", cops_escape_html(paste0("[", tone$label, "]")), "</span>")
  banner <- paste0(
    "<table role=\"presentation\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" border=\"0\"><tr>",
    "<td style=\"background:", tone$bg, ";border-left:5px ",
    if (isTRUE(tone$pattern)) "double" else "solid", " ", tone$color,
    ";padding:16px 20px;border-radius:4px\">",
    if (nzchar(msg$eyebrow)) paste0(
      "<div style=\"font-size:10px;font-weight:700;letter-spacing:.12em;color:", tone$color,
      ";text-transform:uppercase;margin-bottom:6px\">", cops_escape_html(msg$eyebrow), "</div>") else "",
    "<div style=\"margin-bottom:8px\">", badge, "</div>",
    "<h1 class=\"email-title\" style=\"margin:0 0 6px;font-size:20px;font-weight:700;color:#0f172a;",
    "line-height:1.3;overflow-wrap:anywhere\">", cops_escape_html(msg$title), "</h1>",
    if (nzchar(msg$summary)) paste0(
      "<p class=\"email-subtitle\" style=\"margin:0;font-size:13px;color:#475569;line-height:1.55;",
      "white-space:pre-wrap;overflow-wrap:anywhere\">", cops_escape_html(msg$summary), "</p>") else "",
    "</td></tr></table>")
  meta_html <- cops_email_kv_html(msg$meta)
  sections_html <- paste0(vapply(msg$sections, function(sec)
    cops_email_section_html(sec, msg$link), ""), collapse = "")
  action_html <- if (nzchar(msg$action)) paste0(
    "<table class=\"email-section\" role=\"presentation\" width=\"100%\" cellpadding=\"0\"",
    " cellspacing=\"0\" border=\"0\" style=\"width:100%;border-collapse:separate;",
    "border-spacing:0;margin:16px 0\"><tr><td style=\"background:#f8fafc;",
    "border:1px solid #dbe3ee;border-left:4px solid #155eef;border-radius:8px;padding:14px 18px\">",
    "<h2 style=\"margin:0 0 8px;font-size:11px;font-weight:700;color:#64748b;",
    "text-transform:uppercase;letter-spacing:.08em\">Recommended next action</h2>",
    "<p class=\"email-p\" style=\"margin:0;color:#334155;line-height:1.6;white-space:pre-wrap;",
    "overflow-wrap:anywhere\">",
    cops_escape_html(msg$action), "</p></td></tr></table>") else ""
  link_html <- if (!is.null(msg$link)) paste0(
    "<div style=\"margin:20px 0 4px;text-align:center\"><a href=\"", cops_escape_html(msg$link$url),
    "\" style=\"display:inline-block;background:#155eef;color:#ffffff;padding:11px 22px;",
    "border-radius:6px;text-decoration:none;font-weight:700;font-size:13px\">",
    cops_escape_html(msg$link$label), "</a></div>") else ""
  identifier_html <- if (nzchar(msg$identifier)) paste0(
    "<table role=\"presentation\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" border=\"0\">",
    "<tr><td style=\"padding-top:16px;font-size:11px;color:#64748b;overflow-wrap:anywhere\">",
    "Incident / notification: <span style=\"font-family:Consolas,Menlo,monospace\">",
    cops_escape_html(msg$identifier), "</span></td></tr></table>") else ""
  footnote_html <- if (nzchar(msg$footnote)) paste0(
    "<table role=\"presentation\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" border=\"0\">",
    "<tr><td style=\"padding-top:12px;margin-top:18px;border-top:1px solid #e2e8f0;",
    "font-size:10px;color:#94a3b8;line-height:1.5\">", cops_escape_html(msg$footnote),
    "</td></tr></table>") else ""
  cops_email_html_wrap(
    paste0(banner, meta_html, sections_html, action_html, link_html,
           identifier_html, footnote_html),
    max_width = max_width, preheader = msg$preheader, title = msg$title)
}

# Aligned-column text table (the logic formerly in cops_rule_batch_table_text).
# Aligned-column text table (the logic formerly in cops_rule_batch_table_text).
cops_email_table_text <- function(df) {
  if (is.null(df) || !is.data.frame(df) || !nrow(df) || !ncol(df)) return("")
  df[] <- lapply(df, function(col) vapply(seq_along(col), function(i)
    cops_email_cell(col[i]), "", USE.NAMES = FALSE))
  widths <- pmax(nchar(names(df)), vapply(df, function(x) max(nchar(x), 1L), integer(1)))
  fmt <- paste(sprintf("%%-%ds", widths), collapse = " | ")
  header <- do.call(sprintf, c(list(fmt), as.list(names(df))))
  separator <- paste(vapply(widths, function(w) paste(rep("-", w), collapse = ""), ""),
                     collapse = "-+-")
  values <- vapply(seq_len(nrow(df)), function(i)
    do.call(sprintf, c(list(fmt), as.list(df[i, , drop = FALSE]))), "")
  paste(c(header, separator, values), collapse = "\n")
}

#' Events render as the same aligned table in plain text — severity stays
#' an explicit word, identical evidence to the HTML badge table.
cops_email_events_text <- function(events_df, rows_limit = 40L) {
  if (is.null(events_df) || !is.data.frame(events_df) || !nrow(events_df)) {
    return(list(text = "", omitted = 0L))
  }
  omitted <- max(0L, nrow(events_df) - rows_limit)
  if (omitted > 0L) events_df <- utils::head(events_df, rows_limit)
  df <- data.frame(
    Severity = vapply(events_df$severity, function(s) {
      lbl <- cops_email_cell(s)
      if (identical(lbl, "—")) "UNKNOWN" else toupper(lbl)
    }, "", USE.NAMES = FALSE),
    Node = vapply(events_df$node, cops_email_cell, "", USE.NAMES = FALSE),
    Event = vapply(events_df$event, cops_email_cell, "", USE.NAMES = FALSE),
    check.names = FALSE, stringsAsFactors = FALSE)
  list(text = cops_email_table_text(df), omitted = omitted)
}

cops_email_render_text <- function(msg) {
  tone <- COPS_EMAIL_TONES[[msg$tone]] %||% COPS_EMAIL_TONES$info
  # Wrap per hard line — strwrap() alone would collapse every intended
  # break (paragraphs, key: value lines, command blocks) into one flow.
  wrap <- function(x, indent = "") {
    x <- cops_or_dash(x, "")
    if (!nzchar(x)) return(character())
    unlist(lapply(strsplit(x, "\n", fixed = TRUE)[[1]], function(seg) {
      if (!nzchar(seg)) return(indent)
      w <- strwrap(seg, width = 78L, prefix = indent)
      if (!length(w)) indent else w
    }), use.names = FALSE)
  }
  lines <- c(msg$title, paste0("[", tone$label, "]"), wrap(msg$summary), "")
  kv_lines <- function(kv) {
    kv <- cops_email_kv_clean(kv)
    if (!length(kv)) return(character())
    labels <- names(kv)
    w <- max(nchar(labels), 1L)
    vapply(seq_along(kv), function(i)
      paste0(sprintf(paste0("%-", w, "s"), labels[i]), ": ",
             cops_email_cell(kv[[i]])), "")
  }
  lines <- c(lines, kv_lines(msg$meta))
  for (sec in msg$sections) {
    if (nzchar(cops_or_dash(sec$title, ""))) {
      lines <- c(lines, "", sec$title,
                 paste(rep("=", max(6, nchar(sec$title))), collapse = ""))
    }
    if (!is.null(sec$body) && nzchar(cops_or_dash(sec$body, ""))) {
      lines <- c(lines, if (isTRUE(sec$mono)) as.character(sec$body) else wrap(sec$body))
    }
    lines <- c(lines, kv_lines(sec$kv))
    if (!is.null(sec$tiles) && length(sec$tiles)) {
      tile_kv <- stats::setNames(lapply(sec$tiles, function(t) cops_email_cell(t$value)),
                                 vapply(sec$tiles, function(t) cops_or_dash(t$label, ""), ""))
      lines <- c(lines, kv_lines(tile_kv))
    }
    if (!is.null(sec$bullets) && length(sec$bullets)) {
      lines <- c(lines, unlist(lapply(sec$bullets, function(b) wrap(b, "- "))))
    }
    # Events and data tables share the same omitted accounting as HTML.
    omitted <- as.integer(cops_or_dash(sec$omitted, 0L))
    if (is.data.frame(sec$events) && nrow(sec$events) > 0L) {
      ev <- cops_email_events_text(sec$events)
      lines <- c(lines, ev$text)
      omitted <- omitted + ev$omitted
    } else if (!is.null(sec$table) && is.data.frame(sec$table) && nrow(sec$table)) {
      df <- sec$table
      t_omitted <- max(0L, nrow(df) - 40L)
      lines <- c(lines, cops_email_table_text(utils::head(df, 40L)))
      omitted <- omitted + t_omitted
    }
    if (omitted > 0L) {
      lines <- c(lines, paste0("… and ", omitted, " more — open COPS."))
    }
  }
  if (nzchar(msg$action)) {
    lines <- c(lines, "", "Recommended next action", "=======================", wrap(msg$action))
  }
  if (!is.null(msg$link)) lines <- c(lines, "", paste0(msg$link$label, ": "), msg$link$url)
  if (nzchar(msg$identifier)) lines <- c(lines, "", paste0("Incident / notification: ", msg$identifier))
  if (nzchar(msg$footnote)) lines <- c(lines, "", wrap(msg$footnote))
  paste(c(lines, "", "COPS · Cluster Operations Platform & Services"), collapse = "\n")
}

cops_email_render <- function(msg, max_width = 680L) {
  if (!is.list(msg) || is.null(msg$kind)) stop("cops_email_render requires a cops_email_message")
  # Size safety: shrink oversized tables/events until the HTML fits ~200 KB.
  # Every dropped row is banked into sec$omitted so the "… and N more —
  # open COPS" note stays accurate in HTML and text.
  for (attempt in 1:6) {
    html <- cops_email_render_html(msg, max_width)
    if (nchar(html, type = "bytes") <= 200 * 1024) break
    shrunk <- FALSE
    for (s in seq_along(msg$sections)) {
      for (slot in c("table", "events")) {
        tbl <- msg$sections[[s]][[slot]]
        if (!is.null(tbl) && is.data.frame(tbl) && nrow(tbl) > 8L) {
          keep <- max(8L, nrow(tbl) %/% 2L)
          dropped <- nrow(tbl) - keep
          msg$sections[[s]][[slot]] <- utils::head(tbl, keep)
          msg$sections[[s]]$omitted <- as.integer(
            cops_or_dash(msg$sections[[s]]$omitted, 0L)) + dropped
          shrunk <- TRUE
        }
      }
    }
    if (!shrunk) break
  }
  list(subject = msg$subject,
       html = html,
       text = cops_email_render_text(msg))
}

#' Uniform subject: [COPS][<TONE>][<SCOPE>] <text> [| <short_date>], <=120 chars.
cops_email_subject <- function(tone, scope, text, date = NULL) {
  t <- COPS_EMAIL_TONES[[cops_email_tone(tone)]] %||% COPS_EMAIL_TONES$info
  subject <- paste0("[COPS][", t$label, "]",
    if (nzchar(cops_or_dash(scope, ""))) paste0("[", cops_or_dash(scope, ""), "]") else "",
    " ", cops_or_dash(text, ""))
  if (!is.null(date) && nzchar(cops_or_dash(date, ""))) {
    subject <- paste0(subject, " | ", cops_or_dash(date, ""))
  }
  subject <- cops_escape_subject(subject)
  if (nchar(subject) > 120L) subject <- paste0(substr(subject, 1L, 119L), "…")
  subject
}

# ---------------------------------------------------------------------------
# Builders — one per template kind.  `data` is the event/payload list the
# producer already passes to cops_notification_render (or the event list).
# ---------------------------------------------------------------------------

cops_email_build_critical_alert <- function(data) {
  md <- cops_email_metadata_of(data)
  msg <- cops_email_message(
    kind = "critical_alert",
    title = cops_or_dash(data$summary, "Infrastructure alert"),
    tone = data$severity,
    summary = cops_or_dash(data$details, ""),
    eyebrow = trimws(paste(cops_or_dash(data$category, ""), "·", cops_or_dash(data$cluster, ""))),
    meta = list(
      Host = data$hostname, Cluster = data$cluster, Rack = data$rack,
      Component = data$component, Severity = data$severity, Status = data$status,
      `First detected` = cops_email_time(data$first_seen),
      `Last observed` = cops_email_time(data$last_seen),
      Snapshot = cops_email_time(data$snapshot_timestamp)),
    sections = list(cops_email_section("Measured values", kv = list(
      `Previous value` = data$previous_value, `Current value` = data$current_value))),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject(data$severity, data$category,
    paste0(cops_or_dash(data$hostname, "fleet"), " — ", cops_or_dash(data$summary, "alert")))
  msg
}

cops_email_build_recovery <- function(data) {
  msg <- cops_email_message(
    kind = "recovery",
    title = paste0(cops_or_dash(data$hostname, "host"), " recovered"),
    tone = "recovered",
    summary = data$summary,
    eyebrow = "RECOVERY",
    meta = list(
      Host = data$hostname, Cluster = data$cluster, Component = data$component,
      `Original condition` = data$original_summary,
      `First detected` = cops_email_time(data$first_seen),
      Recovered = cops_email_time(data$resolved_at),
      Duration = data$duration,
      Occurrences = data$occurrence_count),
    sections = list(cops_email_section("Resolution", body = data$details)),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject("recovered", "RECOVERY",
    paste0(cops_or_dash(data$hostname, "host"), " — ", cops_or_dash(data$summary, "recovered")))
  msg
}

#' Agent heartbeat lost — the registry's assets.last_seen crossed the shared
#' offline threshold. Meta carries the fields the mission requires:
#' hostname, asset_id, last heartbeat, offline threshold, profile, cluster.
cops_email_build_agent_offline <- function(data) {
  md <- cops_email_metadata_of(data)
  msg <- cops_email_message(
    kind = "agent_offline",
    title = paste0(cops_or_dash(data$hostname, "host"), " agent is offline"),
    tone = "warning",
    summary = cops_or_dash(data$details, data$summary),
    eyebrow = "AGENT LIVENESS",
    meta = list(
      Host = data$hostname, `Asset ID` = cops_or_dash(data$asset_id, md$asset_id),
      `Last heartbeat` = cops_email_time(cops_or_dash(data$agent_last_seen,
        cops_or_dash(md$last_heartbeat, ""))),
      `Offline threshold` = paste0(cops_or_dash(data$agent_offline_sec,
        cops_or_dash(md$offline_threshold_sec, "")), "s"),
      Profile = cops_or_dash(data$profile, md$profile), Cluster = data$cluster,
      `Previous state` = data$previous_value,
      `First detected` = cops_email_time(data$first_seen),
      `Last observed` = cops_email_time(data$last_seen)),
    sections = list(cops_email_section("What this means", body = paste0(
      "The management registry has not received a heartbeat from this node's ",
      "cops-agent within the configured offline window. The authoritative ",
      "liveness signal is the registry heartbeat (assets.last_seen), not an ",
      "SSH or BMC probe."))),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject("warning", "AGENT",
    paste0(cops_or_dash(data$hostname, "host"), " — agent offline"))
  msg
}

#' Agent heartbeat resumed — closes an OPEN AGENT_OFFLINE incident.
cops_email_build_agent_recovered <- function(data) {
  md <- cops_email_metadata_of(data)
  msg <- cops_email_message(
    kind = "agent_recovered",
    title = paste0(cops_or_dash(data$hostname, "host"), " agent heartbeat resumed"),
    tone = "recovered",
    summary = data$summary,
    eyebrow = "AGENT LIVENESS · RECOVERY",
    meta = list(
      Host = data$hostname, `Asset ID` = cops_or_dash(data$asset_id, md$asset_id),
      `Last heartbeat` = cops_email_time(cops_or_dash(data$agent_last_seen,
        cops_or_dash(md$last_heartbeat, ""))),
      `Offline threshold` = paste0(cops_or_dash(data$agent_offline_sec,
        cops_or_dash(md$offline_threshold_sec, "")), "s"),
      Profile = cops_or_dash(data$profile, md$profile), Cluster = data$cluster,
      `Original condition` = data$original_summary,
      `First detected` = cops_email_time(data$first_seen),
      Recovered = cops_email_time(data$resolved_at),
      Duration = data$duration,
      Occurrences = data$occurrence_count),
    sections = list(cops_email_section("Resolution", body = data$details)),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject("recovered", "AGENT",
    paste0(cops_or_dash(data$hostname, "host"), " — agent heartbeat resumed"))
  msg
}

cops_email_build_sel_alert <- function(data) {
  # Producers store SEL evidence in metadata; older callers and template
  # previews supply top-level fields. Preserve both event contracts.
  md <- cops_email_metadata_of(data)
  raw <- cops_or_dash(data$sel_raw, cops_or_dash(md$sel_raw, data$details))
  explanation <- cops_or_dash(data$sel_explanation,
    cops_or_dash(md$sel_explanation, data$summary))
  bmc_ip <- cops_or_dash(data$bmc_ip, md$bmc_ip)
  event_timestamp <- cops_or_dash(data$event_timestamp,
    cops_or_dash(md$event_timestamp, data$first_seen))
  msg <- cops_email_message(
    kind = "sel_alert",
    title = paste0(cops_or_dash(data$hostname, "host"), " — ", cops_or_dash(data$component, "SEL event")),
    tone = data$severity,
    summary = explanation,
    eyebrow = "HARDWARE · SYSTEM EVENT LOG",
    meta = list(
      Host = data$hostname, `BMC IP` = bmc_ip, Severity = data$severity,
      `Event timestamp` = cops_email_time(event_timestamp),
      Component = data$component),
    sections = list(
      cops_email_section("Raw SEL entry", body = raw, mono = TRUE),
      cops_email_section("Explanation", body = explanation)),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject(data$severity, "HARDWARE",
    paste0(cops_or_dash(data$hostname, "host"), " — ", cops_or_dash(data$component, "event")))
  msg
}

cops_email_build_slurm_alert <- function(data) {
  md <- cops_email_metadata_of(data)
  tone <- cops_or_dash(md$tone, cops_or_dash(data$severity, "INFO"))
  msg <- cops_email_message(
    kind = "slurm_alert",
    title = cops_or_dash(data$summary, "Slurm state change"),
    tone = tone,
    summary = cops_or_dash(data$details, ""),
    eyebrow = paste("SLURM", "·", cops_or_dash(data$cluster, "cluster")),
    meta = list(
      Node = data$hostname, Cluster = data$cluster, Partitions = data$partitions,
      `Previous state` = data$previous_value, `Current state` = data$current_value,
      Reason = data$details,
      `Reason set by` = md$reason_set_by, `Reason set at` = cops_email_time(md$reason_set_at)),
    sections = list(
      cops_email_section("State evidence", kv = list(
        Base = md$base, Flags = paste(md$flags %||% character(), collapse = " "),
        Raw = md$raw)),
      cops_email_section("Allocation", kv = list(
        `CPU allocated` = paste0(cops_or_dash(data$cpu_allocated, ""), " / ", cops_or_dash(data$cpu_total, "")),
        `Memory allocated` = paste0(cops_or_dash(data$memory_allocated, ""), " / ", cops_or_dash(data$memory_total, ""))))),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject(tone, "SLURM",
    paste0(cops_or_dash(data$hostname, "node"), " ", cops_or_dash(md$summary_verb, "entered"),
           " ", cops_or_dash(data$current_value, "")))
  msg
}

cops_email_build_maintenance_alert <- function(data) {
  msg <- cops_email_message(
    kind = "maintenance_alert",
    title = cops_or_dash(data$summary, "Maintenance action"),
    tone = "maintenance",
    summary = cops_or_dash(data$details, ""),
    eyebrow = "MAINTENANCE",
    meta = list(
      Host = data$hostname, Cluster = data$cluster,
      `Previous state` = data$previous_value, `Target state` = data$current_value,
      Reason = data$details, Timestamp = cops_email_time(data$snapshot_timestamp)),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject("maintenance", "MAINT",
    paste0(cops_or_dash(data$hostname, "host"), " — ", cops_or_dash(data$summary, "maintenance")))
  msg
}

cops_email_build_power_alert <- function(data) {
  failed <- grepl("fail|error|denied", cops_or_dash(data$details, ""), ignore.case = TRUE)
  msg <- cops_email_message(
    kind = "power_alert",
    title = cops_or_dash(data$summary, "Power action"),
    tone = if (failed) "warning" else "info",
    summary = cops_or_dash(data$details, ""),
    eyebrow = "POWER CONTROL",
    meta = list(
      Host = data$hostname, Cluster = data$cluster,
      `Previous state` = data$previous_value, `Target state` = data$current_value,
      Output = data$details, Timestamp = cops_email_time(data$snapshot_timestamp)),
    action = data$recommendation,
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject(if (failed) "warning" else "info", "POWER",
    paste0(cops_or_dash(data$hostname, "host"), " — ", cops_or_dash(data$summary, "power action")))
  msg
}

cops_email_build_audit_alert <- function(data) {
  msg <- cops_email_message(
    kind = "audit_alert",
    title = cops_or_dash(data$summary, "Audit event"),
    tone = "security",
    summary = cops_or_dash(data$details, ""),
    eyebrow = "AUDIT",
    meta = list(
      Action = data$event_type, Actor = data$source, Target = data$hostname,
      Result = data$details, Reason = data$recommendation,
      Timestamp = cops_email_time(data$snapshot_timestamp)),
    link = cops_email_link(data$cops_url),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject("security", "AUDIT",
    paste0(cops_or_dash(data$summary, "audit event")))
  msg
}

cops_email_build_workload_policy_alert <- function(data) {
  msg <- cops_email_message(
    kind = "workload_policy_alert",
    title = paste0("Login-node ", cops_or_dash(data$policy_label, "workload policy"), " violation"),
    tone = data$severity,
    summary = paste0(cops_or_dash(data$hostname, "host"), ": ",
      cops_or_dash(data$policy_label, "policy"), " threshold exceeded"),
    eyebrow = "LOGIN-NODE WORKLOAD POLICY",
    meta = list(
      Host = data$hostname, Policy = data$policy_label, `Policy id` = data$component,
      Finding = data$finding_id, User = data$username, Process = data$process,
      Workload = data$workload_class,
      Confidence = data$confidence, Measured = data$current_value,
      Threshold = data$threshold, Severity = data$severity, Status = data$status,
      `Evidence collected` = cops_email_time(data$evidence_collected_at),
      `First detected` = cops_email_time(data$first_seen),
      `Last observed` = cops_email_time(data$last_seen)),
    sections = list(cops_email_section("Measurement note", body =
      "CPU values are ps lifetime-average percent of one core (400 = 4 cores-equivalent sustained average).")),
    action = data$recommendation,
    link = cops_email_link(paste0(cops_or_dash(data$cops_url, ""), "/?workload=", cops_or_dash(data$finding_id, "")),
      "Open the finding in COPS"),
    identifier = data$event_id,
    footnote = NULL)
  msg$subject <- cops_email_subject(data$severity, "WORKLOAD",
    paste0("Login-node ", cops_or_dash(data$policy_label, "policy"), " violation — ",
           cops_or_dash(data$hostname, "host")))
  msg
}

cops_email_build_access_pending <- function(data) {
  msg <- cops_email_message(
    kind = "access_pending",
    title = "COPS access request pending",
    tone = "security",
    summary = paste0("Hello ", cops_or_dash(data$username, ""), ","),
    meta = list(User = data$username),
    sections = list(cops_email_section(NULL, body = paste0(
      "Your COPS access request has been received and is pending administrator approval.\n",
      "You will receive another email once your request has been reviewed.\n",
      "If you were not expecting this, no action is needed."))),
    footnote = NULL)
  msg$subject <- "COPS access request pending"
  msg
}

cops_email_build_access_approved <- function(data) {
  steps <- data$next_steps %||% character(0)
  if (!length(steps)) {
    steps <- strsplit(cops_or_dash(data$login_instructions,
      "Open the COPS dashboard and sign in."), "\n", fixed = TRUE)[[1L]]
  }
  msg <- cops_email_message(
    kind = "access_approved",
    title = "COPS access approved",
    tone = "security",
    summary = paste0("Hello ", cops_or_dash(data$username, ""), ", your COPS access request has been approved."),
    meta = list(User = data$username),
    sections = c(
      # The certificate section only exists in local-auth mode — under
      # CAS/SSO the mail is login instructions only, no attachment.
      if (!isTRUE(data$sso)) list(cops_email_section("Server certificate",
        kv = list(
          `CA file` = data$ca_filename,
          `SHA-256 fingerprint` = data$ca_fingerprint,
          `CA expires` = data$ca_expires))),
      list(cops_email_section("Next steps", bullets = steps))),
    link = cops_email_link(data$cops_url),
    footnote = NULL)
  msg$subject <- "COPS Access Approved"
  msg
}

cops_email_build_https_ca_onboarding <- function(data) {
  msg <- cops_email_message(
    kind = "https_ca_onboarding",
    title = "COPS HTTPS root CA",
    tone = "security",
    summary = paste0("Hello ", cops_or_dash(data$username, ""),
      ", verify the SHA-256 fingerprint before installing the attached certificate."),
    meta = list(User = data$username),
    sections = list(
      cops_email_section("Certificate", kv = list(
        File = data$ca_filename, `SHA-256 fingerprint` = data$ca_fingerprint,
        `Root CA expiration` = data$ca_expires)),
      cops_email_section("Installation", bullets = c(
        "Windows: open the attachment, Install Certificate, Local Machine, Trusted Root Certification Authorities.",
        "macOS: add it to the System keychain in Keychain Access, Always Trust.",
        "RHEL/Fedora: copy to /etc/pki/ca-trust/source/anchors/, then sudo update-ca-trust.",
        "Ubuntu/Debian: copy to /usr/local/share/ca-certificates/, then sudo update-ca-certificates."))),
    link = cops_email_link(data$cops_url),
    footnote = "This is a public trust certificate only — it does not authorize access.")
  msg$subject <- "COPS HTTPS root CA"
  msg
}

cops_email_build_temporary_password <- function(data) {
  msg <- cops_email_message(
    kind = "temporary_password",
    title = "COPS temporary password",
    tone = "security",
    # Never put the password in subject or preheader.
    summary = paste0("Hello ", cops_or_dash(data$username, ""),
      ", a temporary COPS password was issued for your account."),
    preheader = "A temporary COPS password was issued",
    meta = list(User = data$username,
      `Expires in` = paste0(cops_or_dash(data$expires_minutes, ""), " minutes")),
    sections = list(
      cops_email_section("Temporary password", body = data$temporary_password, mono = TRUE),
      cops_email_section("To finish password setup", bullets = c(
        "Go to the COPS login page.",
        paste0("Enter your username: ", cops_or_dash(data$username, "")),
        "Sign in using the temporary password above.",
        "Create a new password when prompted."))),
    action = "If you did not request this, contact a COPS administrator immediately.",
    footnote = NULL)
  msg$subject <- "COPS Temporary Password"
  msg
}

cops_email_build_password_changed <- function(data) {
  msg <- cops_email_message(
    kind = "password_changed",
    title = "COPS password changed",
    tone = "security",
    summary = paste0("Hello ", cops_or_dash(data$username, ""),
      ", your COPS password was changed on ", cops_email_time(data$timestamp), "."),
    meta = list(User = data$username,
      Timestamp = cops_email_time(data$timestamp)),
    action = "If you did not perform this action, contact a COPS administrator immediately — local credential recovery is root-managed via cops-authctl.",
    footnote = NULL)
  msg$subject <- "COPS Password Changed"
  msg
}

cops_email_build_daily_digest <- function(data) {
  msg <- cops_email_message(
    kind = "daily_digest",
    title = paste0("Daily Operations Summary — ", cops_or_dash(data$date, "")),
    tone = if (isTRUE(suppressWarnings(as.numeric(data$new_critical)) > 0)) "critical" else
           if (isTRUE(suppressWarnings(as.numeric(data$new_high)) > 0)) "high" else "info",
    summary = "Automated daily incident summary.",
    eyebrow = paste("DAILY DIGEST", "·", cops_or_dash(data$date, "")),
    meta = list(Generated = cops_email_time(data$generated_at)),
    sections = list(
      cops_email_section("Last 24 hours", tiles = list(
        list(label = "New critical", value = cops_or_dash(data$new_critical, "0"), color = "#b91c1c", bg = "#fef2f2", border = "#fecaca"),
        list(label = "New high", value = cops_or_dash(data$new_high, "0"), color = "#c2410c", bg = "#fff7ed", border = "#fed7aa"),
        list(label = "New warnings", value = cops_or_dash(data$new_warning, "0"), color = "#b45309", bg = "#fffbeb", border = "#fde68a"),
        list(label = "Resolved 24h", value = cops_or_dash(data$alerts_resolved, "0"), color = "#15803d", bg = "#f0fdf4", border = "#bbf7d0"))),
      cops_email_section("Fleet", kv = list(
        `Total nodes` = data$nodes_total, Healthy = data$nodes_healthy,
        `Down/critical` = data$nodes_down)),
      cops_email_section("Notable events",
                         events = data$notable_events,
                         body = data$daily_summary)),
    link = cops_email_link(data$cops_url),
    footnote = "Open counts include incidents that began before today.")
  msg$subject <- cops_email_subject(msg$tone, "DAILY",
    paste0("Operations Summary — ", cops_or_dash(data$date, "")),
    date = cops_notify_fmt(data$generated_at_utc %||% data$generated_at %||% data$date,
                           "short_date"))
  msg
}

cops_email_build_weekly_digest <- function(data) {
  msg <- cops_email_message(
    kind = "weekly_digest",
    title = "Weekly Operations Report",
    tone = if (isTRUE(suppressWarnings(as.numeric(data$open_critical)) > 0)) "critical" else
           if (isTRUE(suppressWarnings(as.numeric(data$open_high)) > 0)) "high" else "info",
    summary = paste0("Period: ", cops_or_dash(data$week_start, ""), " through ",
                     cops_or_dash(data$week_end, "")),
    eyebrow = "WEEKLY REPORT",
    sections = list(
      cops_email_section("Fleet", kv = list(
        `Total nodes` = data$nodes_total, Healthy = data$nodes_healthy,
        `Down/critical` = data$nodes_down)),
      cops_email_section("Incident counts", kv = list(
        `Alerts opened` = data$alerts_opened, `Alerts resolved` = data$alerts_resolved,
        `Open critical` = data$open_critical, `Open high` = data$open_high,
        `Open warnings` = data$open_warning)),
      cops_email_section("Summary", body = data$weekly_summary),
      cops_email_section("By area", body = data$clusters_summary)),
    link = cops_email_link(data$cops_url),
    footnote = "Open counts include incidents that began before this reporting period.")
  msg$subject <- cops_email_subject(msg$tone, "WEEKLY",
    paste0("Operations Report — ", cops_or_dash(data$week_start, ""), " to ",
           cops_or_dash(data$week_end, "")))
  msg
}

cops_email_build_test_email <- function(data) {
  msg <- cops_email_message(
    kind = "test_email",
    title = "Notification delivery check",
    tone = "info",
    summary = "This is an explicitly requested COPS notification test.",
    meta = list(
      Recipient = data$recipient %||% tryCatch(cops_notify_test_recipient(), error = function(e) ""),
      Transport = "local sendmail"),
    action = "Local acceptance does not confirm inbox delivery.",
    footnote = cops_email_transport_footnote)
  msg$subject <- "[COPS TEST] Notification delivery check"
  msg
}

#' Custom rule run output: summary tiles + mono output or CSV table.
cops_email_build_custom_rule <- function(rule, result, node_list = character(0)) {
  scope_text <- tryCatch(cops_custom_rule_scope_text(rule), error = function(e)
    cops_or_dash(rule$scope, ""))
  status <- cops_or_dash(result$status, "OK")
  tiles <- data.frame(
    Metric = c("Scope", "Window", "Succeeded", "Failed"),
    Value = c(scope_text,
      paste0(cops_or_dash(result$started_at, "—"), " – ", cops_or_dash(result$finished_at, "—")),
      as.character(result$success_count %||% 0L), as.character(result$failed_count %||% 0L)),
    stringsAsFactors = FALSE)
  sections <- list()
  if (identical(result$output_type, "csv") && is.data.frame(result$data) && ncol(result$data) > 0) {
    df <- result$data
    has_host_col <- tolower(cops_or_dash(names(df)[1], "")) == "hostname"
    if (!has_host_col && length(node_list) > 0 && nrow(df) > 0) {
      df <- data.frame(Hostname = rep_len(node_list, nrow(df)), df,
                       stringsAsFactors = FALSE, check.names = FALSE)
    }
    names(df)[1] <- "Hostname"
    sections <- c(sections, list(cops_email_section("Results", table = df)))
  } else {
    raw <- cops_or_dash(result$output_text, result$stdout)
    if (!nzchar(raw)) raw <- "(no output)"
    sections <- c(sections, list(cops_email_section("Output", body = raw, mono = TRUE)))
    text_body <- NULL
  }
  if (length(node_list) > 0) {
    sections <- c(sections, list(cops_email_section("Target nodes", table =
      data.frame(Node = node_list, stringsAsFactors = FALSE))))
  }
  msg <- cops_email_message(
    kind = "custom_rule",
    title = cops_or_dash(rule$name, "Custom rule"),
    tone = if (identical(status, "OK")) "info" else "warning",
    summary = cops_or_dash(rule$description, ""),
    eyebrow = "CUSTOM RULE",
    meta = list(Scope = scope_text,
      `Nodes` = if (length(node_list)) length(node_list) else NULL,
      `Started` = cops_email_time(result$started_at),
      `Finished` = cops_email_time(result$finished_at),
      Succeeded = result$success_count %||% 0L,
      Failed = result$failed_count %||% 0L,
      Status = if (!identical(status, "OK")) status else NULL),
    sections = sections,
    identifier = result$run_id,
    footnote = NULL)
  msg$subject <- paste0("[COPS][CUSTOM] ",
    gsub("[\r\n]", " ", as.character(rule$name)),
    if (!identical(status, "OK")) paste0(" — ", status) else "")
  msg
}

# ---------------------------------------------------------------------------
# Rule engine mails (per-node, grouped, recovery, batch aggregation)
# ---------------------------------------------------------------------------

#' Operator templates produce subject + a body paragraph; the message renders
#' the structured shell around them.  `rows` is the grouped-node data.frame
#' (Hostname/Value/Threshold/Cluster/Rack) for grouped sends.
cops_email_build_rule_alert <- function(rule, subject, body, rows = NULL,
                                        hostname = NULL, unit = "") {
  service <- identical(cops_or_dash(rule$condition_type, "metric_threshold"),
                       "service_availability")
  title <- tryCatch(cops_rule_suggested_name(rule), error = function(e)
    cops_or_dash(rule$name, "Rule"))
  msg <- cops_email_message(
    kind = "rule_alert",
    title = cops_or_dash(title, cops_or_dash(rule$name, "Rule")),
    tone = rule$severity,
    summary = cops_or_dash(body, ""),
    eyebrow = if (service) "SERVICE RULE" else "METRIC RULE",
    meta = list(
      `Rule` = cops_or_dash(rule$name, ""), Host = hostname,
      Metric = cops_or_dash(rule$metric, ""), Operator = cops_or_dash(rule$operator, ""),
      Threshold = paste0(cops_or_dash(rule$threshold, ""), " ", unit),
      Scope = tryCatch(cops_rule_scope_label(rule), error = function(e) cops_or_dash(rule$scope_type, ""))),
    sections = if (!is.null(rows) && is.data.frame(rows) && nrow(rows))
      list(cops_email_section("Triggered nodes", table = rows)) else list(),
    link = cops_email_link(),
    footnote = NULL)
  msg$subject <- subject
  msg
}

cops_email_build_rule_recovery <- function(rule, subject, body, rows = NULL,
                                           hostname = NULL, unit = "") {
  msg <- cops_email_build_rule_alert(rule, subject, body, rows, hostname, unit)
  msg$kind <- "rule_recovery"
  msg$tone <- "recovered"
  msg
}

#' Aggregated batch mail — replaces cops_rule_batch_table_html/_text.
cops_email_build_rule_batch <- function(rows, rule, start_text, end_text,
                                        triggered_count = sum(rows$State == "TRIGGERED"),
                                        recovered_count = sum(rows$State == "RECOVERED")) {
  all_recovered <- recovered_count > 0L && recovered_count == nrow(rows)
  condition_name <- tryCatch(cops_rule_suggested_name(rule), error = function(e)
    cops_or_dash(rule$name, "Rule"))
  description <- cops_or_dash(rule$description, "")
  if (!nzchar(trimws(description))) {
    description <- tryCatch(cops_rule_suggested_description(rule), error = function(e) "")
  }
  msg <- cops_email_message(
    kind = "rule_batch",
    title = condition_name,
    tone = if (all_recovered) "recovered" else cops_or_dash(rule$severity, "HIGH"),
    summary = cops_or_dash(description, ""),
    eyebrow = paste("RULE", "·", cops_or_dash(rule$name, "")),
    meta = list(
      Scope = paste0(cops_or_dash(rule$scope_type, "all"),
        if (nzchar(cops_or_dash(rule$scope_value, ""))) paste0(" (", rule$scope_value, ")") else ""),
      Window = paste0(start_text, if (nzchar(cops_or_dash(end_text, "")) && end_text != "Immediate")
        paste0(" – ", end_text) else ""),
      Triggered = triggered_count, Recovered = recovered_count),
    sections = list(cops_email_section("Triggered / recovered nodes", table = rows)),
    link = cops_email_link(),
    footnote = "Only nodes that triggered or recovered during this batch are shown.")
  msg
}

# ---------------------------------------------------------------------------
# Feed digests
# ---------------------------------------------------------------------------
# cops_notify_feed_label() lives in notification_config.R — the shared
# definition every load order resolves (it was duplicated here and in
# notification_ui.R, where source order decided which copy won).

#' Structured per-feed digest message from a cops_notify_feed_events() frame.
cops_email_build_digest <- function(events, feed, window_start, window_end,
                                    group_by = "severity", rows_limit = 40L) {
  now <- window_end
  label <- cops_notify_feed_label(feed)
  scope <- switch(feed,
    slurm_activity = "SLURM", slurm_alerts = "SLURM", sel_alerts = "SEL",
    audit_alerts = "AUDIT", workload_alerts = "WORKLOAD",
    security_alerts = "SECURITY", power_actions = "POWER",
    recovery_alerts = "RECOVERY", maintenance_actions = "MAINT",
    hardware_alerts = "HARDWARE", collection_alerts = "COLLECTION",
    warning_digest = "WARNING", critical_alerts = "CRITICAL",
    high_alerts = "HIGH", toupper(strsplit(feed, "_", fixed = TRUE)[[1]][1]))
  n <- nrow(events)
  col_or <- function(nm, fill = "") {
    v <- events[[nm]]
    if (is.null(v)) rep(fill, n) else as.character(v)
  }
  ev_severity <- col_or("severity", "INFO")
  ev_host <- col_or("hostname")
  ev_state <- col_or("current_value")
  ev_summary <- col_or("summary")
  ev_first <- col_or("first_seen")
  ev_resolved <- col_or("resolved_at")
  sev_order <- c("CRITICAL", "HIGH", "WARNING", "INFO")
  sev_rank <- match(toupper(ev_severity), sev_order)
  sev_rank[is.na(sev_rank)] <- 5L
  stamp_col <- if (identical(feed, "recovery_alerts")) ev_resolved else ev_first
  stamp_num <- vapply(stamp_col, function(x) {
    t <- cops_notify_parse_time(x)
    if (is.na(t)) 0 else as.numeric(t)
  }, numeric(1))
  ord <- order(sev_rank, stamp_num, method = "radix")
  counts <- vapply(sev_order, function(s) sum(toupper(ev_severity) == s), integer(1))
  if (identical(feed, "recovery_alerts")) counts <- c(counts, RECOVERED = n)
  is_slurm <- grepl("^slurm", feed)
  dominant <- sev_order[which(counts[sev_order] > 0)][1]
  tone <- if (identical(feed, "recovery_alerts")) "recovered" else
          if (is.na(dominant)) "info" else tolower(dominant)
  state_col <- if (is_slurm) "State" else "Summary"
  tz_tag <- tryCatch(format(now, "%Z", tz = cops_notify_display_tz()),
                     error = function(e) "")
  time_col <- if (nzchar(tz_tag)) paste0("Time (", tz_tag, ")") else "Time"
  display_tz <- cops_notify_display_tz()
  same_day <- identical(
    format(cops_notify_parse_time(window_start), "%Y-%m-%d", tz = display_tz),
    format(now, "%Y-%m-%d", tz = display_tz))
  # Same-day windows read as clock times — the header carries the zone and
  # the eyebrow carries the date; spanning windows keep month/day context.
  stamp_text <- if (same_day) {
    vapply(stamp_col, function(x) cops_notify_fmt(x, "time"), "", USE.NAMES = FALSE)
  } else {
    vapply(stamp_col, function(x) {
      t <- cops_notify_parse_time(x)
      if (is.na(t)) cops_or_dash(as.character(x)[1], "")
      else paste0(format(t, "%b %d", tz = display_tz), ", ", cops_notify_fmt(t, "time"))
    }, "", USE.NAMES = FALSE)
  }
  table_df <- data.frame(
    stamp_text,
    Node = ifelse(nzchar(ev_host) & !is.na(ev_host), ev_host, "fleet"),
    check.names = FALSE, stringsAsFactors = FALSE)
  names(table_df)[1] <- time_col
  table_df[[state_col]] <- if (is_slurm) ev_state else ev_summary
  # Severity column prints the tone label, never a raw enum alone.
  table_df$Severity <- vapply(ev_severity, function(s)
    COPS_EMAIL_TONES[[cops_email_tone(s)]]$label, "", USE.NAMES = FALSE)
  # Per-severity sections, rows sorted by time; at most rows_limit rows
  # across the whole digest, then "… and N more — open COPS".
  shown_idx <- head(ord, rows_limit)
  omitted_total <- n - length(shown_idx)
  sections <- list()
  for (s in sev_order) {
    idx <- shown_idx[toupper(ev_severity[shown_idx]) == s]
    if (!length(idx)) next
    sections <- c(sections, list(cops_email_section(
      paste0(s, " (", sum(toupper(ev_severity) == s), ")"),
      table = table_df[idx, , drop = FALSE])))
  }
  if (omitted_total > 0L && length(sections)) {
    sections[[length(sections)]]$omitted <- omitted_total
  }
  tiles <- list(list(label = "Total", value = n))
  for (s in sev_order) {
    if (counts[[s]] == 0L) next
    tiles <- c(tiles, list(list(label = COPS_EMAIL_TONES[[cops_email_tone(s)]]$label,
      value = counts[[s]], color = COPS_EMAIL_TONES[[cops_email_tone(s)]]$color,
      bg = COPS_EMAIL_TONES[[cops_email_tone(s)]]$bg,
      border = COPS_EMAIL_TONES[[cops_email_tone(s)]]$border)))
  }
  if (identical(feed, "recovery_alerts")) {
    tiles <- c(tiles, list(list(label = "RECOVERED", value = n,
      color = COPS_EMAIL_TONES$recovered$color, bg = COPS_EMAIL_TONES$recovered$bg,
      border = COPS_EMAIL_TONES$recovered$border)))
  }
  sections <- c(list(cops_email_section("Counts", tiles = tiles)), sections)
  meta <- list(
    `Feed` = label,
    `Period` = cops_notify_fmt_range(window_start, now))
  msg <- cops_email_message(
    kind = paste0("feed_", feed),
    title = paste0("COPS ", label, " Digest"),
    tone = tone,
    summary = paste0(n, " event", if (n == 1L) "" else "s", " in this window."),
    eyebrow = cops_notify_fmt_range(window_start, now),
    meta = meta,
    sections = sections,
    link = cops_email_link(),
    footnote = NULL)
  if (n > 0L) {
    unit_label <- if (is_slurm) paste0(n, " scheduler events") else paste0(n, " events")
    msg$subject <- cops_email_subject(tone, scope, unit_label,
      date = cops_notify_fmt(now, "short_date"))
  }
  msg
}
