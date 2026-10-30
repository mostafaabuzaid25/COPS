# =============================================================================
# pdu_ui.R — dedicated PDU (infrastructure) drawer
#
# PDUs are infrastructure, not servers — this drawer has its own header
# (name, asset_id, rack bay, vendor/model/serial/firmware, management IP),
# status badges (HEALTH / SNMP / LAST POLL / DATA QUALITY / SOURCE), and
# operational tabs: Overview, Phases & Banks, Outlets, Environment,
# Events, Source & Diagnostics.
#
# Provenance is explicit: infrastructure telemetry shows Source: SNMP;
# server data is Source: Agent; server OOB control is OOB Provider:
# FreeIPMI.  A missing metric family renders its tab with an honest
# unavailable note — never a fabricated zero.
# =============================================================================

#' Resolve an SNMP infrastructure asset record for a drawer target:
#' asset_id, hostname, or the rack-PDU device name.
cops_pdu_find_asset <- function(name) {
  assets <- cops_snmp_load_assets()
  if (!nrow(assets)) return(NULL)
  want <- tolower(trimws(cops_or_dash(name, "")))
  hit <- assets[tolower(assets$asset_id) == want |
                tolower(assets$hostname) == want, , drop = FALSE]
  if (!nrow(hit)) return(NULL)
  as.list(hit[1L, , drop = FALSE])
}

#' Small labelled metric card.
cops_pdu_metric_card <- function(label, value, unit = "", quality = "good") {
  cls <- switch(quality, good = "good", stale = "warn",
                unavailable = "bad", error = "bad", "neutral")
  div(class = paste0("cops-pdu-metric cops-pdu-metric-", cls),
    div(class = "cops-pdu-metric-value",
      if (is.na(value)) "—" else paste0(
        format(round(as.numeric(value), 2), big.mark = ","),
        if (nzchar(unit)) paste0(" ", unit))),
    div(class = "cops-pdu-metric-label", label))
}

cops_pdu_metric <- function(metrics, name) {
  m <- metrics[[name]]
  if (is.null(m) || !identical(m$quality %||% "unavailable", "good")) {
    return(list(value = NA, unit = "", quality = "unavailable"))
  }
  list(value = m$value, unit = cops_or_dash(m$unit, ""),
       quality = m$quality %||% "good")
}

#' Seconds-ago label for the LAST POLL badge.
cops_pdu_poll_age <- function(snap) {
  ts <- cops_or_dash(snap$collected_at %||%
                     snap$diagnostics$last_poll %||% "", "")
  if (!nzchar(ts)) return("never")
  t <- tryCatch(as.POSIXct(ts, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
                error = function(e) NA)
  if (is.na(t)) return("unknown")
  secs <- as.integer(difftime(Sys.time(), t, units = "secs"))
  if (secs < 5) "just now" else if (secs < 90) sprintf("%d sec ago", secs)
  else if (secs < 5400) sprintf("%d min ago", secs %/% 60L)
  else sprintf("%d h ago", secs %/% 3600L)
}

#' The dedicated PDU drawer — static frame + live snapshot data.
cops_pdu_drawer <- function(asset, snap = NULL, telemetry = NULL) {
  snap <- snap %||% cops_snmp_read_snapshot(
    cops_or_dash(asset$asset_id, "")) %||% list()
  metrics <- snap$metrics %||% list()
  diag <- snap$diagnostics %||% list()
  quality <- cops_or_dash(snap$quality, "unavailable")
  profile <- cops_or_dash(snap$profile %||% asset$snmp_profile, "generic")
  bay <- cops_or_dash(asset$bay %||% asset$slot, "")
  health <- if (identical(quality, "good")) "Healthy" else
    if (identical(quality, "stale")) "Stale" else "Unavailable"
  cred_state <- cops_or_dash(diag$credential, "missing")
  cred_ref <- cops_or_dash(asset$snmp_credential_ref, "")
  # Classification vs configuration vs polling are three separate facts:
  #   snmp_configured  — an snmp_assets.csv row exists for this device.
  #     cops_infra_resolve_asset() always sets the flag explicitly; when the
  #     field is absent the asset came straight from snmp_assets.csv (via
  #     cops_pdu_find_asset) and is configured by definition.  Only an
  #     explicit FALSE means "recognized infrastructure without an SNMP
  #     endpoint".
  #   credential       — the referenced credential resolved server-side
  #   reachability     — derived ONLY from an actual poll result, never
  #                      inferred from either of the above
  snmp_cfg <- if (is.null(asset$snmp_configured)) TRUE
    else isTRUE(asset$snmp_configured)
  if (!nzchar(cred_ref)) cred_state <- "missing"
  reach <- if (!snmp_cfg) "not configured" else
    if (!length(snap)) "awaiting first poll" else
    switch(quality, good = "reachable", stale = "stale", "unreachable")
  dev_class <- toupper(cops_or_dash(asset$device_class, "pdu"))
  refresh_label <- sprintf("REFRESH %s",
    if (dev_class %in% c("PDU", "SWITCH", "UPS", "ROUTER", "FABRIC"))
      dev_class else "DEVICE")
  # Provenance: the consolidated poller may serve data over SNMP, the
  # device web card (HTTP), or both — show what actually produced it.
  src_label <- cops_or_dash(snap$source %||% diag$provider, "SNMP")
  transports <- diag$transports %||% list()
  transport_line <- if (length(transports)) paste(vapply(
    names(transports), function(tn) {
      t <- transports[[tn]]
      if (isTRUE(t$attempted) == FALSE && identical(tn, "http"))
        return(sprintf("%s: not attempted", toupper(tn)))
      sprintf("%s: %s", toupper(tn),
              if (isTRUE(t$ok)) "ok" else cops_or_dash(t$error, "failed"))
    }, character(1)), collapse = " · ") else "—"

  metric <- function(nm) cops_pdu_metric(metrics, nm)
  card <- function(label, nm) {
    m <- metric(nm)
    cops_pdu_metric_card(label, m$value, m$unit, m$quality)
  }
  badge <- function(label, value, cls = "info") {
    span(class = paste0("cops-pdu-badge cops-pdu-badge-", cls),
         span(class = "cops-pdu-badge-label", label),
         span(class = "cops-pdu-badge-value", value))
  }

  header <- div(class = "cops-drawer-head cops-pdu-head",
    div(class = "cops-drawer-title",
        cops_or_dash(asset$hostname %||% asset$asset_id, "PDU")),
    div(class = "cops-drawer-sub",
      paste(c(sprintf("Asset %s", cops_or_dash(asset$asset_id, "—")),
              sprintf("Rack %s", cops_or_dash(asset$rack, "—")),
              if (nzchar(bay)) sprintf("Bay %s", bay),
              cops_or_dash(asset$vendor, ""), cops_or_dash(asset$model, "")),
            collapse = "  ·  ")),
    div(class = "cops-drawer-pills",
      badge("HEALTH", if (!snmp_cfg) "Not configured" else
            if (!length(snap)) "Awaiting first poll" else health,
            if (!length(snap)) "neutral" else
            switch(quality, good = "good", stale = "warn", "bad")),
      badge("REACHABILITY", reach,
            if (!snmp_cfg || !length(snap)) "neutral" else
            switch(quality, good = "good", stale = "warn", "bad")),
      badge("LAST POLL", cops_pdu_poll_age(snap), "info"),
      badge("DATA QUALITY", quality,
            switch(quality, good = "good", stale = "warn", "bad")),
      badge("SOURCE", sprintf("%s / %s", src_label, profile), "neutral"),
      if (snmp_cfg)
        cops_action_button("pdu_refresh", refresh_label,
                           icon = shiny::icon("sync"),
                           class = "btn btn-sm btn-primary")),
    div(class = "cops-pdu-idline",
      paste(c(sprintf("Serial %s", cops_or_dash(asset$serial, "—")),
              sprintf("Firmware %s", cops_or_dash(asset$firmware, "—")),
              sprintf("Mgmt %s", cops_or_dash(asset$management_ip, "—"))),
            collapse = "   ")))

  overview <- tagList(
    if (!snmp_cfg) div(class = "cops-banner cops-banner-warn",
      "Infrastructure asset recognized — no SNMP management endpoint is ",
      "configured. Telemetry requires an snmp_assets.csv row; see the ",
      "Source tab for diagnostics."),
    if (snmp_cfg && !length(snap)) div(class = "cops-banner cops-banner-info",
      "No SNMP telemetry has been collected yet."),
    div(class = "cops-section-title", "Electrical"),
    div(class = "cops-pdu-metric-grid",
      card("Total Active Power", "power.output_watts"),
      card("Input Power", "power.input_watts"),
      card("Input Voltage", "electrical.voltage_volts"),
      card("Input Current", "electrical.current_amps"),
      card("Apparent Power", "electrical.apparent_power_va"),
      card("Power Factor", "electrical.power_factor"),
      card("Frequency", "electrical.frequency_hz"),
      card("Energy", "energy.kwh"),
      card("Capacity Used", "power.capacity_used_pct")),
    div(class = "cops-section-title", "Health"),
    div(class = "cops-pdu-health",
      cops_kv("Input health", cops_or_dash(
        metric("health.status")$value, "unavailable")),
      cops_kv("Breaker health", cops_or_dash(
        metric("health.breaker")$value, "not exposed")),
      cops_kv("Phase balance", cops_or_dash(
        metric("health.phase_balance")$value, "not exposed")),
      cops_kv("Overload warning", cops_or_dash(
        metric("health.overload")$value, "none")),
      cops_kv("Temperature alarm", cops_or_dash(
        metric("health.temp_alarm")$value, "none")),
      cops_kv("Communication", if (identical(quality, "good"))
              "collector OK" else sprintf("unavailable (%s)",
              cops_or_dash(snap$diagnostics$error, "no poll")))))

  phases <- tagList(
    div(class = "cops-section-title", "Phases / Banks"),
    cops_pdu_phases_ui(asset, snap, metrics))

  outlets <- tagList(
    div(class = "cops-section-title", "Outlets (read-only)"),
    cops_pdu_outlets_ui(asset, snap))

  env <- tagList(
    div(class = "cops-section-title", "Environment"),
    div(class = "cops-pdu-metric-grid",
      card("Temperature", "temperature.celsius"),
      card("Humidity", "humidity.percent"),
      card("Door", "sensor.door"),
      card("Leak", "sensor.leak"),
      card("Airflow", "sensor.airflow")),
    if (!any(vapply(c("temperature.celsius", "humidity.percent",
                      "sensor.door", "sensor.leak", "sensor.airflow"),
        function(nm) identical(cops_pdu_metric(metrics, nm)$quality,
                               "good"), logical(1))))
      div(class = "cops-empty",
        "This device exposes no environment sensors through the selected profile."))

  events <- tagList(
    div(class = "cops-section-title", "Events / Alarms"),
    cops_pdu_events_ui(snap))

  source_tab <- tagList(
    div(class = "cops-section-title", "Source & Diagnostics"),
    cops_kv("Provider", src_label),
    cops_kv("Poll transports", transport_line),
    cops_kv("Device class", dev_class),
    cops_kv("SNMP asset", if (snmp_cfg) "Configured" else "Not configured"),
    cops_kv("SNMP version", cops_or_dash(diag$version %||%
             asset$snmp_version, "—")),
    cops_kv("Profile", profile),
    cops_kv("Management IP", cops_or_dash(asset$management_ip, "—")),
    cops_kv("Poll latency", if (!is.null(diag$latency_ms))
            sprintf("%s ms", diag$latency_ms) else "—"),
    cops_kv("Last successful poll", cops_or_dash(diag$last_poll, "Never")),
    cops_kv("Last failed poll", cops_or_dash(diag$last_failed_poll, "—")),
    cops_kv("Snapshot", if (!length(snap)) "Missing" else
            sprintf("Present (%s)", quality)),
    cops_kv("Error", cops_or_dash(diag$error, "none")),
    cops_kv("Credential", cred_state),
    cops_kv("Credential ref", if (nzchar(cred_ref)) cred_ref else "—"),
    cops_kv("Reachability", reach),
    if (!snmp_cfg) div(class = "cops-banner cops-banner-warn",
      strong("SNMP_ASSET_NOT_CONFIGURED"),
      " — infrastructure asset recognized; no SNMP management endpoint ",
      "is configured. Add an snmp_assets.csv row (snmp_profile, ",
      "snmp_version, snmp_credential_ref) to enable polling."),
    if (snmp_cfg && !length(snap)) div(class = "cops-banner cops-banner-info",
      strong("awaiting_first_poll"),
      " — no SNMP telemetry has been collected yet. The scheduled ",
      "collector will poll on its next cadence tick, or use ",
      refresh_label, " to poll now."),
    if (snmp_cfg && !nzchar(cred_ref)) div(class = "cops-banner cops-banner-warn",
      strong("SNMP credential reference missing"),
      " — the asset row has no snmp_credential_ref."),
    div(class = "cops-pdu-note",
      "Credential material is resolved server-side by reference and is never displayed."),
    div(class = "cops-section-title", "Metric → OID map"),
    cops_pdu_oid_map_ui(metrics))

  tagList(
    header,
    shiny::tabsetPanel(
      shiny::tabPanel("Overview", shiny::br(), overview),
      shiny::tabPanel("Phases & Banks", shiny::br(), phases),
      shiny::tabPanel("Outlets", shiny::br(), outlets),
      shiny::tabPanel("Environment", shiny::br(), env),
      shiny::tabPanel("Events", shiny::br(), events),
      shiny::tabPanel("Source", shiny::br(), source_tab)))
}

#' Phases/banks from indexed table data — rendered only when the profile
#' exposes them; the table records ride in snapshot$tables.
cops_pdu_phases_ui <- function(asset, snap, metrics) {
  tables <- snap$tables %||% list()
  phases <- tables$phases %||% list()
  banks <- tables$banks %||% list()
  if (!length(phases) && !length(banks)) {
    return(div(class = "cops-empty",
      "No phase/bank detail exposed by this profile — nothing is invented."))
  }
  mk_row <- function(nm, rec) {
    shiny::tags$tr(
      shiny::tags$td(nm),
      shiny::tags$td(cops_or_dash(rec$voltage, "—")),
      shiny::tags$td(cops_or_dash(rec$current, "—")),
      shiny::tags$td(cops_or_dash(rec$power, "—")),
      shiny::tags$td(cops_or_dash(rec$apparent, "—")),
      shiny::tags$td(cops_or_dash(rec$power_factor, "—")),
      shiny::tags$td(cops_or_dash(rec$utilization_pct, "—")),
      shiny::tags$td(cops_or_dash(rec$state, "—")))
  }
  tagList(
    if (length(phases)) shiny::tags$table(
      class = "table table-condensed cops-pdu-table",
      shiny::tags$thead(shiny::tags$tr(
        lapply(c("Phase", "V", "A", "W", "VA", "PF", "Util %", "State"),
               shiny::tags$th))),
      shiny::tags$tbody(lapply(names(phases), function(nm)
        mk_row(nm, phases[[nm]])))),
    if (length(banks)) tagList(
      div(class = "cops-section-title", "Banks"),
      shiny::tags$table(
        class = "table table-condensed cops-pdu-table",
        shiny::tags$thead(shiny::tags$tr(
          lapply(c("Bank", "V", "A", "W", "VA", "PF", "Util %", "State"),
                 shiny::tags$th))),
        shiny::tags$tbody(lapply(names(banks), function(nm)
          mk_row(nm, banks[[nm]]))))))
}

cops_pdu_outlets_ui <- function(asset, snap) {
  outlets <- (snap$tables %||% list())$outlets %||% list()
  if (!length(outlets)) {
    return(div(class = "cops-empty",
      "No outlet table exposed by this profile."))
  }
  shiny::tags$table(class = "table table-condensed cops-pdu-table",
    shiny::tags$thead(shiny::tags$tr(lapply(
      c("Outlet", "Name", "State", "Voltage", "Current", "Power",
        "Energy", "Alarm", "Last Updated"), shiny::tags$th))),
    shiny::tags$tbody(lapply(names(outlets), function(idx) {
      o <- outlets[[idx]]
      shiny::tags$tr(
        shiny::tags$td(idx), shiny::tags$td(cops_or_dash(o$name, "")),
        shiny::tags$td(cops_or_dash(o$state, "—")),
        shiny::tags$td(cops_or_dash(o$voltage, "—")),
        shiny::tags$td(cops_or_dash(o$current, "—")),
        shiny::tags$td(cops_or_dash(o$power, "—")),
        shiny::tags$td(cops_or_dash(o$energy, "—")),
        shiny::tags$td(cops_or_dash(o$alarm, "")),
        shiny::tags$td(cops_or_dash(o$updated, "—")))
    })))
}

cops_pdu_events_ui <- function(snap) {
  ev <- snap$events %||% list()
  if (!length(ev)) {
    return(div(class = "cops-empty", "No active alarms or events."))
  }
  lapply(ev, function(e) {
    cops_ds_alert(sprintf("%s — %s",
      cops_display_label(tolower(cops_or_dash(e$severity, "info"))),
      cops_or_dash(e$message, "")),
      switch(cops_or_dash(e$severity, "info"),
        critical = "bad", warning = "warn", "info"))
  })
}

cops_pdu_oid_map_ui <- function(metrics) {
  if (!length(metrics)) {
    return(div(class = "cops-empty", "No metrics normalized yet."))
  }
  shiny::tags$table(class = "table table-condensed cops-pdu-table",
    shiny::tags$thead(shiny::tags$tr(lapply(
      c("Normalized metric", "Source ref (OID/URL)", "Last raw value"),
      shiny::tags$th))),
    shiny::tags$tbody(lapply(names(metrics), function(nm) {
      m <- metrics[[nm]]
      shiny::tags$tr(
        shiny::tags$td(nm),
        shiny::tags$td(shiny::tags$code(cops_or_dash(m$vendor_oid, ""))),
        shiny::tags$td(if (is.na(m$value %||% NA)) "—" else
          as.character(m$value)))
    })))
}
