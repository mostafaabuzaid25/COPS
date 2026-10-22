# R/notification_time.R — canonical notification timestamps and display time
#
# Stored timestamps are always UTC in the ISO "Z" form
# ("%Y-%m-%dT%H:%M:%SZ").  cops_notify_parse_time() in
# notification_config.R reads both this shape and the legacy %z offsets
# written by earlier versions.  Display formatting funnels through
# cops_notify_display_tz() so every mail and UI surface uses one zone.

cops_notify_timestamp <- function(time = Sys.time()) {
  if (!inherits(time, "POSIXt")) time <- cops_notify_parse_time(time)
  format(time, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

#' Display timezone for rendered mail and UI.  Precedence:
#' notifications.yml display_timezone > COPS_NOTIFY_DISPLAY_TZ >
#' site.yml display_timezone > "America/New_York" (the RCCI deployment
#' default — a deployment default, not a product assumption).  An
#' unrecognized zone degrades to UTC rather than failing.
cops_notify_display_tz <- function() {
  tz <- tryCatch(as.character(COPS_NOTIFICATION_CFG$display_timezone)[1],
    error = function(e) NA_character_)
  if (is.na(tz) || !nzchar(tz)) {
    env <- trimws(Sys.getenv("COPS_NOTIFY_DISPLAY_TZ", ""))
    if (nzchar(env)) tz <- env
  }
  if (is.na(tz) || !nzchar(tz)) {
    tz <- tryCatch(as.character(cops_site()$display_timezone)[1],
      error = function(e) NA_character_)
  }
  if (is.na(tz) || !nzchar(tz)) tz <- "America/New_York"
  if (!tz %in% OlsonNames()) tz <- "UTC"
  tz
}

#' Human display time in the configured zone.  Zone abbreviation comes
#' from the formatted instant itself so EST/EDT transitions are correct.
cops_notify_fmt <- function(x, style = c("datetime", "time", "date", "short_date", "range"),
                            tz = cops_notify_display_tz()) {
  style <- match.arg(style)
  parsed <- cops_notify_parse_time(x)
  if (is.na(parsed)) return(cops_or_dash(as.character(x)[1], ""))
  if (style == "range") return(cops_notify_fmt_range(parsed, parsed, tz))
  zone <- format(parsed, "%Z", tz = tz)
  hour <- function(v) sub("^0", "", format(v, "%I:%M %p", tz = tz))
  switch(style,
    datetime = paste(format(parsed, "%b %d, %Y", tz = tz), hour(parsed), zone),
    time = hour(parsed),
    date = format(parsed, "%B %d, %Y", tz = tz),
    short_date = format(parsed, "%b %d", tz = tz))
}

#' Range in the display zone: same-day ranges print one date, an end
#' time, and one zone tag; cross-day ranges show both dates.
cops_notify_fmt_range <- function(start, end, tz = cops_notify_display_tz()) {
  s <- cops_notify_parse_time(start)
  e <- cops_notify_parse_time(end)
  if (is.na(s) || is.na(e)) {
    return(paste(cops_or_dash(as.character(start)[1], ""), "-",
                 cops_or_dash(as.character(end)[1], "")))
  }
  hour <- function(v) sub("^0", "", format(v, "%I:%M %p", tz = tz))
  zone <- format(e, "%Z", tz = tz)
  same_day <- identical(format(s, "%Y-%m-%d", tz = tz), format(e, "%Y-%m-%d", tz = tz))
  if (same_day) {
    paste0(format(s, "%B %d, %Y", tz = tz), " \u00b7 ", hour(s), " \u2013 ", hour(e), " ", zone)
  } else {
    paste0(format(s, "%b %d, %Y", tz = tz), " ", hour(s), " \u2013 ",
           format(e, "%b %d, %Y", tz = tz), " ", hour(e), " ", zone)
  }
}

#' Recursively rewrite ISO timestamp fields in a render payload to the
#' display timezone.  Keys ending in `_at`, `_seen`, or `timestamp`
#' (which covers `generated_at` and `*_timestamp`) whose scalar value
#' parses are replaced with the display string and gain a sibling
#' `<key>_utc` with the raw UTC ISO value.  Traverses nested lists and
#' data frames; anything unparseable is left untouched.
cops_notify_normalize_times <- function(x) {
  time_key <- function(nm) grepl("(_at|_seen|timestamp)$", nm)
  if (is.data.frame(x)) {
    for (nm in names(x)) x[[nm]] <- cops_notify_normalize_times(x[[nm]])
    return(x)
  }
  if (!is.list(x)) return(x)
  extra <- list()
  for (nm in names(x)) {
    v <- x[[nm]]
    if (is.list(v) || is.data.frame(v)) {
      x[[nm]] <- cops_notify_normalize_times(v)
    } else if (is.character(v) && length(v) == 1L && !is.na(v) &&
               nzchar(v) && time_key(nm)) {
      parsed <- cops_notify_parse_time(v)
      if (!is.na(parsed)) {
        x[[nm]] <- cops_notify_fmt(parsed, "datetime")
        extra[[paste0(nm, "_utc")]] <- cops_notify_timestamp(parsed)
      }
    }
  }
  c(x, extra)
}
