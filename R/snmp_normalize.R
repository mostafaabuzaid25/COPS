# =============================================================================
# snmp_normalize.R — vendor OID values -> normalized COPS datapoints
#
# Every record carries full provenance: asset, source_type="snmp",
# collector="cops-snmp", metric, value, unit, timestamps, quality,
# profile, and the vendor OID the reading came from.  A failed or absent
# OID yields quality=unavailable/stale — never a fabricated zero.
# =============================================================================

COPS_SNMP_BAD_VALUES <- c(
  "nosuchobject", "nosuchinstance", "no such object", "no such instance",
  "endofmibview", "no more variables", "timeout", "unreachable")

#' TRUE when a Net-SNMP output value is an error marker, not a reading.
cops_snmp_is_bad_value <- function(raw) {
  v <- tolower(trimws(cops_or_dash(raw, "")))
  !nzchar(v) || v %in% COPS_SNMP_BAD_VALUES ||
    grepl("no such|timeout|end of mib|unreachable|refused", v)
}

#' Strip the Net-SNMP type decoration ("INTEGER: 12", "Gauge32: 4",
#' 'STRING: "x"', "Timeticks: (123)") and coerce to a number/string.
cops_snmp_clean_value <- function(raw) {
  v <- trimws(cops_or_dash(raw, ""))
  v <- sub("^[A-Za-z0-9 -]+:\\s*", "", v)          # "INTEGER: 12" -> "12"
  v <- sub("^\\((\\d+)\\)\\s*.*$", "\\1", v)        # Timeticks "(1234) 0:00:12"
  v <- gsub('^"|"$', "", v)                          # STRING: "text"
  trimws(v)
}

#' Normalize one OID reading into a COPS datapoint record.
#' `def` is the profile OID entry: list(oid, unit, scale, type, cadence).
cops_snmp_normalize_value <- function(raw, def, asset, profile_name,
                                      collected_at, received_at) {
  base <- list(
    asset_id = cops_or_dash(asset$asset_id %||% asset$hostname, ""),
    source_type = "snmp", collector = "cops-snmp",
    unit = cops_or_dash(def$unit, ""),
    collected_at = collected_at, received_at = received_at,
    profile = cops_or_dash(profile_name, "generic"),
    vendor_oid = cops_or_dash(def$oid, ""))
  if (cops_snmp_is_bad_value(raw)) {
    return(c(base, list(metric = NA_character_, value = NA,
                        quality = "unavailable")))
  }
  clean <- cops_snmp_clean_value(raw)
  scale <- suppressWarnings(as.numeric(cops_or_dash(def$scale, "1")))
  if (!is.finite(scale)) scale <- 1
  num <- suppressWarnings(as.numeric(clean))
  if (is.finite(num)) {
    return(c(base, list(value = num * scale, quality = "good",
                        type = "numeric")))
  }
  c(base, list(value = clean, quality = "good", type = "string"))
}

#' Normalize a full poll result: `results` is a named list of raw Net-SNMP
#' outputs keyed by normalized metric name (missing/empty = unavailable).
cops_snmp_normalize <- function(asset, profile, results,
                                collected_at = NULL, received_at = NULL) {
  collected_at <- collected_at %||% format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ",
                                           tz = "UTC")
  received_at <- received_at %||% collected_at
  pname <- cops_or_dash(profile$name, "generic")
  recs <- list()
  for (metric in names(profile$oids %||% list())) {
    def <- profile$oids[[metric]]
    rec <- cops_snmp_normalize_value(
      results[[metric]] %||% "", def, asset, pname,
      collected_at, received_at)
    rec$metric <- metric
    recs[[metric]] <- rec
  }
  recs
}

#' Fold normalized records into the collection snapshot shape: metrics,
#' events (health/alarms), and a compact diagnostics block.
cops_snmp_snapshot <- function(asset, profile, results,
                               poll_meta = list()) {
  recs <- cops_snmp_normalize(asset, profile, results,
                              received_at = format(
                                Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  metrics <- recs[!vapply(recs, function(r) is.na(r$metric), logical(1))]
  quality <- if (!length(metrics)) "unavailable" else if (
    any(vapply(metrics, function(r) r$quality == "good", logical(1))))
    "good" else "unavailable"
  list(
    asset_id = cops_or_dash(asset$asset_id %||% asset$hostname, ""),
    device_class = cops_or_dash(asset$device_class, "other_snmp"),
    source = "SNMP", collector = "cops-snmp",
    profile = cops_or_dash(profile$name, "generic"),
    quality = quality,
    metrics = metrics,
    events = cops_snmp_events(asset, profile, metrics),
    diagnostics = modifyList(list(
      provider = "SNMP", version = cops_or_dash(asset$snmp_version, "2c"),
      credential = if (isTRUE(poll_meta$credential_ok)) "configured"
                   else "missing"),
      poll_meta),
    collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
}

#' Active-alarm records normalized to COPS Events — only from metrics the
#' profile actually exposes; nothing is invented.
cops_snmp_events <- function(asset, profile, metrics) {
  events <- list()
  for (nm in names(metrics)) {
    m <- metrics[[nm]]
    if (!identical(m$type, "numeric")) next
    alarm <- cops_or_dash(profile$oids[[nm]]$alarm, "")
    thr <- suppressWarnings(as.numeric(
      cops_or_dash(profile$oids[[nm]]$threshold, "")))
    if (identical(alarm, "over") && is.finite(thr) &&
        is.finite(m$value) && m$value > thr) {
      events[[length(events) + 1L]] <- list(
        asset_id = m$asset_id, severity = "warning",
        kind = "threshold", metric = nm,
        message = sprintf("%s %.2f%s exceeds %.2f%s",
                          nm, m$value, m$unit, thr, m$unit),
        source_type = "snmp", collector = "cops-snmp",
        at = m$received_at)
    }
    if (identical(alarm, "nonzero") && is.finite(m$value) && m$value != 0) {
      events[[length(events) + 1L]] <- list(
        asset_id = m$asset_id, severity = "critical",
        kind = "alarm", metric = nm,
        message = sprintf("%s alarm active (%.0f)", nm, m$value),
        source_type = "snmp", collector = "cops-snmp",
        at = m$received_at)
    }
  }
  events
}
