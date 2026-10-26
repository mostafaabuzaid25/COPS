# =============================================================================
# services/infra_poll_service.R — CopsInfraPoll: consolidated infra transport
#
# SNMP (services/snmp_service.R) stays the primary transport.  This service
# adds a read-only HTTP transport for devices whose management card serves
# telemetry pages but whose SNMP agent is unreachable — today: legacy
# Vertiv RPC2 cards ("Vertiv Rack PDU Card" / MPH/MPX firmware) which
# expose /rpc/rpcAps.htm + receptacle/sensor lists over plain HTTP.
#
# cops_infra_poll_asset() is the single entry point for all infra polls:
#   1. SNMP poll (existing boundary, credentials never leave the conf file)
#   2. HTTP fallback when SNMP failed, timed out, or returned gaps —
#      "if SNMP times out, ignore it and poll the other source"
#   3. Merge — every metric/table row SNMP left unavailable is filled
#      from HTTP so a working transport never leaves missing data.
#
# Provenance is honest per record: each metric keeps source_type
# ("snmp"/"http") and collector; the snapshot diagnostics list every
# transport attempted with its own ok/error/latency.  A dead device still
# yields quality "unavailable" — never a fabricated zero.
#
# Security properties:
#   * GET-only; no POST, no cookies, no session or credential material
#   * management address validated with the same rules as cops_snmp_exec
#   * fetch_fn is the explicit test seam — production always curls
# =============================================================================

# --- HTTP fetch seam -------------------------------------------------------

#' Build `http(s)://<host><path>` for a validated management address.
cops_infra_http_url <- function(asset, path, scheme = "http") {
  host <- trimws(cops_or_dash(asset$management_ip %||%
                              asset$ip %||% asset$hostname, ""))
  if (!nzchar(host) || grepl("[^A-Za-z0-9.:-]", host)) return(NULL)
  paste0(scheme, "://", host, path)
}

#' GET one page.  `fetch_fn(cmd_string) -> list(ok|status, stdout, stderr)`
#' is the test-injection seam mirroring cops_snmp_exec's `exec_fn` —
#' production callers never pass it.  The marker line appended by
#' `-w` carries the HTTP status so callers never re-request headers.
cops_infra_http_fetch <- function(asset, path, scheme = "http",
                                  timeout_sec = 6L, connect_sec = 3L,
                                  fetch_fn = NULL) {
  url <- cops_infra_http_url(asset, path, scheme = scheme)
  if (is.null(url)) {
    return(list(ok = FALSE, error = "invalid_management_address"))
  }
  marker <- "__COPS_HTTP_CODE__"
  cmd <- sprintf(
    "curl -sS --compressed -k -m %d --connect-timeout %d --max-filesize 2097152 -w '\\n%s:%%{http_code}' %s",
    as.integer(timeout_sec), as.integer(connect_sec), marker,
    shQuote(url))
  t0 <- proc.time()[3]
  run <- fetch_fn %||% exec_local_bash
  res <- tryCatch(run(cmd), error = function(e)
    list(status = 1L, stdout = "", stderr = conditionMessage(e)))
  latency <- round((proc.time()[3] - t0) * 1000)
  res_ok <- isTRUE(res$ok) || identical(res$status %||% -1L, 0L)
  raw <- cops_or_dash(res$stdout, "")
  m <- regexpr(paste0(marker, ":([0-9]{3})\\s*$"), raw, perl = TRUE)
  code <- 0L
  if (m > 0) {
    code <- as.integer(sub(".*:", "",
      regmatches(raw, m), fixed = FALSE))
    raw <- substr(raw, 1, m - 1L)
  }
  if (!res_ok) {
    detail <- trimws(cops_or_dash(res$stderr, ""))
    if (!nzchar(detail)) detail <- "http_fetch_failed"
    if (nchar(detail) > 160) detail <- substr(detail, 1, 160)
    return(list(ok = FALSE, error = detail, latency_ms = latency,
                http_code = code))
  }
  if (code <= 0L) {
    return(list(ok = FALSE, error = "http_no_response",
                latency_ms = latency, http_code = code))
  }
  list(ok = TRUE, body = raw, http_code = code, latency_ms = latency)
}

# --- HTML table helpers (base R; pages are legacy tag soup) ---------------

#' Extract a `<div id="X">…</table>` block's raw HTML.
.cops_html_area <- function(html, area_id) {
  pat <- sprintf('<div id="%s"[^>]*>([\\s\\S]*?)</table>', area_id)
  m <- regexpr(pat, html, perl = TRUE)
  if (m < 0) return("")
  regmatches(html, m)
}

#' Strip tags + collapse entities from one cell's inner HTML.
.cops_cell_text <- function(x) {
  x <- gsub("<script[^>]*>.*?</script>", " ", x, perl = TRUE)
  x <- gsub("<[^>]+>", " ", x, perl = TRUE)
  x <- gsub("&nbsp;|&#160;", " ", x)
  x <- gsub("&amp;", "&", x)
  trimws(gsub("\\s+", " ", x))
}

#' Split an HTML block into per-row cell text lists.
.cops_table_rows <- function(block, cell_pat = "<td[^>]*>(.*?)</td>") {
  rows <- gregexpr("<tr[^>]*>.*?</tr>", block, perl = TRUE)[[1L]]
  if (length(rows) == 1L && rows[1L] == -1L) return(list())
  trs <- regmatches(block, gregexpr("<tr[^>]*>.*?</tr>", block,
                                    perl = TRUE))[[1L]]
  lapply(trs, function(tr) {
    cells <- regmatches(tr, gregexpr(cell_pat, tr, perl = TRUE))[[1L]]
    unname(vapply(cells, .cops_cell_text, character(1)))
  })
}

#' Parse a `label | value | unit` data table (RpcStatusArea/RpcInfoArea
#' shape) into a named list of list(value, unit).
.cops_parse_kv_table <- function(block) {
  out <- list()
  for (cells in .cops_table_rows(block)) {
    if (length(cells) < 2L) next
    label <- cells[1L]
    if (!nzchar(label) ||
        grepl("supported|ratings|settings", tolower(label))) next
    out[[label]] <- list(
      value = cells[if (length(cells) >= 3L) length(cells) - 1L else 2L],
      unit = if (length(cells) >= 3L) cells[length(cells)] else "")
  }
  out
}

#' Numeric parse of a Vertiv table value ("3.65", "-", "20.52").
.cops_num <- function(x) {
  v <- suppressWarnings(as.numeric(gsub("[^0-9.+-]", "", x)))
  if (length(v) == 0L || !is.finite(v)) NA_real_ else v
}

# --- Vertiv RPC2 ("Vertiv Rack PDU Card") parser ---------------------------

#' Parse one rpcAps.htm page: PDU explorer rows (label/line/amps/%load)
#' plus the selected module's Status / Alarm / Settings / Info tables.
cops_vertiv_aps_parse <- function(html) {
  out <- list(modules = list(), status = list(), alarms = list(),
              settings = list(), info = list())
  if (!nzchar(cops_or_dash(html, ""))) return(out)

  # -- PDU explorer rows --------------------------------------------------
  # A row carrying LoadInstance('std:N...') starts module N's block; the
  # following rows (no link) are continuation lines L2/L3 of the same
  # module.  Cells of interest live in <td class="mmDetail">.
  trs <- regmatches(html, gregexpr("<tr[^>]*>.*?</tr>", html,
                                   perl = TRUE))[[1L]]
  cur_module <- 0L
  for (tr in trs) {
    inst <- regmatches(tr, regexpr(
      "LoadInstance\\('([^']+)'\\)", tr, perl = TRUE))
    cells <- regmatches(tr, gregexpr(
      '<td[^>]*class="mmDetail"[^>]*>(.*?)</td>', tr, perl = TRUE))[[1L]]
    # Drop the graph-bar column before textifying so indexes stay aligned.
    cells <- cells[!vapply(cells, function(c)
      grepl("graphContainer|graphIndicator", c), logical(1))]
    texts <- vapply(cells, .cops_cell_text, character(1))
    texts <- texts[nzchar(texts)]
    if (length(inst) && nzchar(inst)) {
      tok <- sub("LoadInstance\\('([^']+)'\\).*", "\\1", inst)
      cur_module <- suppressWarnings(as.integer(
        strsplit(sub("^std:", "", tok), "[._:]", perl = TRUE)[[1L]][1L]))
      if (!is.finite(cur_module)) cur_module <- length(out$modules) + 1L
      key <- sprintf("pdu%d", cur_module)
      if (is.null(out$modules[[key]]))
        out$modules[[key]] <- list(label = "", lines = list())
      lab <- texts[!grepl("^L[0-9]+$", texts) &
                   !grepl("^[0-9.]+$", texts)]
      if (length(lab)) out$modules[[key]]$label <- lab[1L]
    }
    line_i <- grep("^L[0-9]+$", texts)
    if (length(line_i) && cur_module > 0L) {
      i <- line_i[1L]
      amps <- .cops_num(texts[i + 1L] %||% "")
      pct <- .cops_num(texts[i + 2L] %||% "")
      out$modules[[sprintf("pdu%d", cur_module)]]$lines[[texts[i]]] <-
        list(line = texts[i], amps = amps, pct = pct)
    }
  }

  # -- Detail areas for the module this page describes --------------------
  out$status <- .cops_parse_kv_table(.cops_html_area(html, "RpcStatusArea"))
  out$settings <- .cops_parse_kv_table(.cops_html_area(html, "RpcSettingArea"))
  out$info <- .cops_parse_kv_table(.cops_html_area(html, "RpcInfoArea"))
  # Alarm area: event name + status text rows.
  for (cells in .cops_table_rows(.cops_html_area(html, "RpcAlarmArea"))) {
    cells <- cells[nzchar(cells)]
    if (length(cells) < 2L) next
    nm <- cells[length(cells) - 1L]; st <- cells[length(cells)]
    if (grepl("supported events|^$", tolower(nm))) next
    out$alarms[[nm]] <- st
  }
  # License plate: "PDU: N" identifies which module this page's detail
  # areas belong to (root page = module 1).
  m <- regexpr("PDU:&nbsp;\\s*([0-9]+)", html, perl = TRUE)
  out$page_module <- if (m > 0)
    suppressWarnings(as.integer(gsub("[^0-9]", "",
      regmatches(html, m)))) else NA_integer_
  out
}

#' Receptacle list rows -> outlets table {name, state, updated}.
cops_vertiv_outlets_parse <- function(html) {
  out <- list()
  if (!nzchar(cops_or_dash(html, ""))) return(out)
  trs <- regmatches(html, gregexpr('<tr[^>]*id="[^"]+"[^>]*>.*?</tr>',
                                   html, perl = TRUE))[[1L]]
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  for (tr in trs) {
    cells <- regmatches(tr, gregexpr("<td[^>]*>(.*?)</td>", tr,
                                     perl = TRUE))[[1L]]
    if (length(cells) < 3L) next
    label <- .cops_cell_text(cells[1L])
    rid <- .cops_cell_text(cells[2L])
    if (!nzchar(rid)) next
    state <- regmatches(cells[3L], regexpr('title="([^"]+)"', cells[3L],
                                           perl = TRUE))
    state <- if (length(state)) gsub('title="|"', "", state) else ""
    out[[rid]] <- list(name = label,
                       state = if (nzchar(state)) state else NULL,
                       updated = now)
  }
  out
}

#' Sensor list rows -> sensor readings (Type/Label/Value/Status columns).
cops_vertiv_sensors_parse <- function(html) {
  out <- list()
  if (!nzchar(cops_or_dash(html, ""))) return(out)
  for (cells in .cops_table_rows(html)) {
    cells <- cells[nzchar(cells)]
    if (length(cells) < 4L) next
    if (grepl("select a sensor|^type$|^label$", tolower(cells[1L]))) next
    out[[length(out) + 1L]] <- list(
      type = cells[2L], label = cells[3L],
      value = cells[length(cells) - 1L],
      status = cells[length(cells)])
  }
  out
}

# --- Vertiv RPC2 poll ------------------------------------------------------

#' Detect the card family from the landing page.
cops_vertiv_family <- function(root_body, http_code) {
  b <- cops_or_dash(root_body, "")
  if (grepl("monitor/monitorLayout.htm|Vertiv Rack PDU Card|isMPX|rpcMonitorNavTree",
            b)) return("rpc2")
  if (grepl("UMS device|web/initialize.htm|login.html", b) ||
      http_code %in% c(301L, 302L, 303L)) return("ums")
  "unknown"
}

#' Poll a legacy Vertiv RPC2 card over HTTP.  Returns
#' list(ok, snapshot|error, family, pages) — snapshot matches the
#' cops_snmp_snapshot() shape so the drawer and collectors need no schema
#' change.  All data is read-only GETs.
cops_vertiv_rpc2_poll <- function(asset, fetch_fn = NULL) {
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  pages <- list()
  root <- cops_infra_http_fetch(asset, "/", fetch_fn = fetch_fn)
  if (!isTRUE(root$ok)) {
    return(list(ok = FALSE, family = "unreachable",
                error = cops_or_dash(root$error, "unreachable"),
                latency_ms = root$latency_ms, pages = pages))
  }
  family <- cops_vertiv_family(root$body, root$http_code)
  if (identical(family, "ums")) {
    return(list(ok = FALSE, family = "ums",
                error = "ums_auth_required",
                latency_ms = root$latency_ms, pages = pages))
  }
  if (!identical(family, "rpc2")) {
    return(list(ok = FALSE, family = family,
                error = "unrecognized_http_card",
                latency_ms = root$latency_ms, pages = pages))
  }
  pages$root <- root$http_code

  aps <- cops_infra_http_fetch(asset, "/rpc/rpcAps.htm",
                               fetch_fn = fetch_fn)
  if (!isTRUE(aps$ok) || !nzchar(cops_or_dash(aps$body, ""))) {
    return(list(ok = FALSE, family = "rpc2",
                error = cops_or_dash(aps$error, "rpcAps_empty"),
                latency_ms = (root$latency_ms %||% 0) +
                             (aps$latency_ms %||% 0), pages = pages))
  }
  pages$rpcAps <- aps$http_code
  parsed <- cops_vertiv_aps_parse(aps$body)

  # Per-module detail pages: the root page describes module 1 (its license
  # plate).  Each LoadInstance token names a module's own detail page.
  instances <- unique(regmatches(aps$body, gregexpr(
    "std:[0-9][0-9._:]*", aps$body, perl = TRUE))[[1L]])
  module_pages <- list()
  first_mod <- suppressWarnings(as.integer(
    cops_or_dash(parsed$page_module, "1")))
  if (!is.finite(first_mod)) first_mod <- 1L
  module_pages[[as.character(first_mod)]] <- parsed
  for (inst in instances) {
    mod_n <- suppressWarnings(as.integer(
      strsplit(sub("^std:", "", inst), "[._:]", perl = TRUE)[[1L]][1L]))
    if (!is.finite(mod_n) || as.character(mod_n) %in% names(module_pages))
      next
    det <- cops_infra_http_fetch(
      asset, sprintf("/dp/%s/rpc/rpcAps.htm", inst), fetch_fn = fetch_fn)
    if (!isTRUE(det$ok)) next
    pages[[sprintf("dp_%s", inst)]] <- det$http_code
    dp <- cops_vertiv_aps_parse(det$body)
    key <- suppressWarnings(as.integer(cops_or_dash(dp$page_module, "")))
    module_pages[[as.character(if (is.finite(key)) key else mod_n)]] <- dp
  }

  # Optional detail pages — failures are non-fatal.
  recp <- cops_infra_http_fetch(asset, "/rpc/rpcReceptacleListData.htm",
                                fetch_fn = fetch_fn)
  outlets <- if (isTRUE(recp$ok))
    cops_vertiv_outlets_parse(recp$body) else list()
  if (isTRUE(recp$ok)) pages$receptacles <- recp$http_code
  snsr <- cops_infra_http_fetch(asset, "/rpc/rpcSensorListData.htm",
                                fetch_fn = fetch_fn)
  sensors <- if (isTRUE(snsr$ok))
    cops_vertiv_sensors_parse(snsr$body) else list()
  if (isTRUE(snsr$ok)) pages$sensors <- snsr$http_code

  # --- Normalize into the SNMP snapshot shape -----------------------------
  mods <- module_pages[order(as.integer(names(module_pages)))]
  mk_rec <- function(metric, value, unit, type = "numeric", src) {
    rec <- list(
      asset_id = cops_or_dash(asset$asset_id %||% asset$hostname, ""),
      source_type = "http", collector = "cops-infra-http",
      metric = metric, value = value, unit = unit,
      collected_at = now, received_at = now,
      quality = if (is.na(value)) "unavailable" else "good",
      type = type, profile = cops_or_dash(asset$snmp_profile, "vertiv"),
      vendor_oid = src)
    rec
  }
  metrics <- list()
  sum_or <- function(vals) if (any(is.finite(vals))) sum(vals, na.rm = TRUE)
                          else NA_real_
  watts <- vapply(mods, function(m)
    .cops_num((m$status[["PDU Total Input Power"]] %||% list())$value),
    numeric(1))
  energy <- vapply(mods, function(m)
    .cops_num((m$status[["PDU Accumulated Energy"]] %||% list())$value),
    numeric(1))
  freqs <- vapply(mods, function(m)
    .cops_num((m$status[["PEM Line Frequency"]] %||% list())$value),
    numeric(1))
  volts <- unlist(lapply(mods, function(m)
    vapply(c("PDU Voltage L1-L2", "PDU Voltage L2-L3",
             "PDU Voltage L3-L1"),
      function(k) .cops_num((m$status[[k]] %||% list())$value),
      numeric(1))))
  line_amps <- unlist(lapply(mods, function(m)
    vapply(c("PDU Current L1", "PDU Current L2", "PDU Current L3"),
      function(k) .cops_num((m$status[[k]] %||% list())$value),
      numeric(1))))
  line_pct <- unlist(lapply(mods, function(m)
    vapply(grep("Percent L[0-9]+ Current Utilization",
                names(m$status), value = TRUE),
      function(k) .cops_num((m$status[[k]] %||% list())$value),
      numeric(1))))

  metrics[["power.input_watts"]] <- mk_rec(
    "power.input_watts", sum_or(watts), "W",
    src = "http:/rpc/rpcAps.htm#PduTotalInputPower")
  metrics[["energy.kwh"]] <- mk_rec(
    "energy.kwh", sum_or(energy), "kWh",
    src = "http:/rpc/rpcAps.htm#PduAccumulatedEnergy")
  metrics[["electrical.frequency_hz"]] <- mk_rec(
    "electrical.frequency_hz",
    if (any(is.finite(freqs))) freqs[is.finite(freqs)][1L] else NA_real_,
    "Hz", src = "http:/rpc/rpcAps.htm#PemLineFrequency")
  metrics[["electrical.voltage_volts"]] <- mk_rec(
    "electrical.voltage_volts",
    if (any(is.finite(volts))) mean(volts[is.finite(volts)]) else NA_real_,
    "V", src = "http:/rpc/rpcAps.htm#PduVoltageLL")
  metrics[["electrical.current_amps"]] <- mk_rec(
    "electrical.current_amps",
    if (any(is.finite(line_amps))) max(line_amps[is.finite(line_amps)])
    else NA_real_,
    "A", src = "http:/rpc/rpcAps.htm#PduCurrentLines")
  metrics[["power.capacity_used_pct"]] <- mk_rec(
    "power.capacity_used_pct",
    if (any(is.finite(line_pct))) max(line_pct[is.finite(line_pct)])
    else NA_real_,
    "%", src = "http:/rpc/rpcAps.htm#PduPctUtilization")

  info <- mods[[1L]]$info %||% list()
  metrics[["inventory.model"]] <- mk_rec(
    "inventory.model",
    (info[["PEM Model"]] %||% list())$value %||% NA,
    "", type = "string", src = "http:/rpc/rpcAps.htm#PemModel")
  metrics[["inventory.serial"]] <- mk_rec(
    "inventory.serial",
    (info[["PEM Serial Number"]] %||% list())$value %||% NA,
    "", type = "string", src = "http:/rpc/rpcAps.htm#PemSerial")
  metrics[["inventory.firmware"]] <- mk_rec(
    "inventory.firmware",
    (info[["Firmware Version"]] %||% list())$value %||% NA,
    "", type = "string", src = "http:/rpc/rpcAps.htm#Firmware")
  metrics[["system.name"]] <- mk_rec(
    "system.name",
    cops_or_dash(asset$hostname %||% asset$asset_id, NA),
    "", type = "string", src = "http:/#agent")

  # Environment sensors (temperature/humidity) when the card exposes any.
  for (s in sensors) {
    ty <- tolower(cops_or_dash(s$type, ""))
    v <- .cops_num(cops_or_dash(s$value, ""))
    if (grepl("temp", ty))
      metrics[["temperature.celsius"]] <- mk_rec(
        "temperature.celsius", v, "°C",
        src = "http:/rpc/rpcSensorListData.htm")
    if (grepl("humid", ty))
      metrics[["humidity.percent"]] <- mk_rec(
        "humidity.percent", v, "%",
        src = "http:/rpc/rpcSensorListData.htm")
  }

  # Health: any supported-alarm row not "Inactive" is an active condition.
  # Values arrive named (regmatches keeps match text as names) — unname
  # before identical() or every "Inactive" reads as active.
  active <- unlist(lapply(mods, function(m)
    names(m$alarms)[vapply(m$alarms, function(s)
      tolower(unname(s)) != "inactive", logical(1))]))
  metrics[["health.status"]] <- mk_rec(
    "health.status",
    if (!length(active)) "normal" else sprintf("%d active", length(active)),
    "", type = "string", src = "http:/rpc/rpcAps.htm#Alarms")

  metrics <- metrics[!vapply(metrics, is.null, logical(1))]
  good_n <- sum(vapply(metrics, function(r)
    identical(r$quality, "good"), logical(1)))

  # Phase table — line amps/%load come from the explorer rows on the root
  # page (parsed$modules, keys "pduN"); per-line voltage comes from that
  # module's own detail block in module_pages.
  phases <- list()
  for (mk in names(parsed$modules)) {
    m_explorer <- parsed$modules[[mk]]
    detail <- module_pages[[sub("^pdu", "", mk)]] %||% list()
    dstatus <- detail$status %||% list()
    lbl <- cops_or_dash(m_explorer$label, mk)
    for (ln in names(m_explorer$lines)) {
      l <- m_explorer$lines[[ln]]
      v <- switch(ln,
        L1 = .cops_num((dstatus[["PDU Voltage L1-L2"]] %||% list())$value),
        L2 = .cops_num((dstatus[["PDU Voltage L2-L3"]] %||% list())$value),
        L3 = .cops_num((dstatus[["PDU Voltage L3-L1"]] %||% list())$value),
        NA_real_)
      phases[[sprintf("%s.%s", mk, ln)]] <- list(
        module = mk, label = lbl, line = ln,
        voltage = v, current = l$amps,
        utilization_pct = l$pct,
        state = "normal", updated = now)
    }
  }

  # Events — only genuinely active alarms; never invent quiet devices.
  events <- list()
  for (mi in names(mods)) {
    for (anm in names(mods[[mi]]$alarms)) {
      st <- tolower(unname(cops_or_dash(mods[[mi]]$alarms[[anm]], "")))
      if (identical(st, "inactive") || !nzchar(st)) next
      events[[length(events) + 1L]] <- list(
        asset_id = cops_or_dash(asset$asset_id %||% asset$hostname, ""),
        severity = if (grepl("fail", anm, fixed = TRUE)) "critical"
                   else "warning",
        kind = "alarm", metric = anm,
        message = sprintf("pdu%s %s: %s", mi, anm,
                          mods[[mi]]$alarms[[anm]]),
        source_type = "http", collector = "cops-infra-http", at = now)
    }
  }

  snap <- list(
    asset_id = cops_or_dash(asset$asset_id %||% asset$hostname, ""),
    device_class = cops_or_dash(asset$device_class, "pdu"),
    source = "HTTP", collector = "cops-infra-http",
    profile = cops_or_dash(asset$snmp_profile, "vertiv_liebert"),
    quality = if (good_n > 0L) "good" else "unavailable",
    metrics = metrics,
    tables = modifyList(list(), c(
      if (length(phases)) list(phases = phases),
      if (length(outlets)) list(outlets = outlets))),
    events = events,
    diagnostics = list(
      provider = "HTTP", family = "vertiv_rpc2",
      pages = pages,
      last_poll = now),
    collected_at = now, ok = TRUE)
  list(ok = good_n > 0L, family = "rpc2", snapshot = snap,
       modules = length(mods), pages = pages)
}

# --- Consolidation ---------------------------------------------------------

#' Merge an HTTP snapshot into an SNMP snapshot.  SNMP good metrics win;
#' HTTP fills every slot SNMP left unavailable — the union is what the
#' drawer displays.  Per-record provenance keeps the actual source.
cops_infra_merge_snapshots <- function(snmp_snap, http_snap) {
  if (is.null(snmp_snap)) return(http_snap)
  if (is.null(http_snap)) return(snmp_snap)
  merged <- snmp_snap
  # metrics: prefer good; tie prefers the SNMP primary.
  for (nm in unique(c(names(snmp_snap$metrics %||% list()),
                      names(http_snap$metrics %||% list())))) {
    s <- (snmp_snap$metrics %||% list())[[nm]]
    h <- (http_snap$metrics %||% list())[[nm]]
    pick <- if (is.null(s)) h else
      if (is.null(h)) s else
      if (identical(s$quality, "good")) s else
      if (identical(h$quality, "good")) h else s
    merged$metrics[[nm]] <- pick
  }
  # tables: per-table-name row union; SNMP rows win on key collision.
  for (tn in unique(c(names(snmp_snap$tables %||% list()),
                      names(http_snap$tables %||% list())))) {
    st <- (snmp_snap$tables %||% list())[[tn]] %||% list()
    ht <- (http_snap$tables %||% list())[[tn]] %||% list()
    merged$tables[[tn]] <- modifyList(ht, st)
  }
  # events: concat + dedupe on kind+metric+message.
  ev <- c(snmp_snap$events %||% list(), http_snap$events %||% list())
  if (length(ev)) {
    keys <- vapply(ev, function(e) paste(
      cops_or_dash(e$kind, ""), cops_or_dash(e$metric, ""),
      cops_or_dash(e$message, ""), sep = "|"), character(1))
    ev <- ev[!duplicated(keys)]
  }
  merged$events <- ev
  merged$quality <- if (any(vapply(merged$metrics, function(r)
    identical(r$quality, "good"), logical(1)))) "good" else "unavailable"
  srcs <- unique(c(if (length(snmp_snap$metrics)) "SNMP" else NULL,
                   if (length(http_snap$metrics)) "HTTP" else NULL))
  merged$source <- paste(srcs, collapse = "+")
  merged$collector <- "cops-infra"
  merged$diagnostics$provider <- merged$source
  merged
}

#' Consolidated infra poll — THE entry point for all infra collection.
#' Order per the deployment contract: SNMP is authoritative when it
#' answers; HTTP (Vertiv web card) fills any gap or carries the whole
#' poll when SNMP times out.  Both attempts land in diagnostics$transports
#' so the drawer can show exactly which transport produced the data.
cops_infra_poll_asset <- function(asset, cadence = "fast",
                                  profiles = NULL, exec_fn = NULL,
                                  fetch_fn = NULL) {
  snmp <- tryCatch(
    cops_snmp_poll_asset(asset, cadence = cadence,
                         profiles = profiles, exec_fn = exec_fn),
    error = function(e) list(ok = FALSE,
      error = sprintf("snmp_transport_error: %s", conditionMessage(e))))
  snmp_snap <- if (isTRUE(snmp$ok)) snmp else snmp$snapshot
  snmp_good <- isTRUE(snmp$ok) && any(vapply(
    (snmp_snap %||% list())$metrics %||% list(), function(r)
    identical(r$quality, "good"), logical(1)))
  snmp_gaps <- isTRUE(snmp$ok) && any(vapply(
    (snmp_snap %||% list())$metrics %||% list(), function(r)
    !identical(r$quality, "good"), logical(1)))

  # HTTP transport today only understands Vertiv PDU web cards.
  need_http <- identical(tolower(cops_or_dash(asset$device_class, "")),
                         "pdu") && (!snmp_good || snmp_gaps)
  http <- NULL
  if (need_http) {
    http <- tryCatch(
      cops_vertiv_rpc2_poll(asset, fetch_fn = fetch_fn),
      error = function(e) list(ok = FALSE,
        error = sprintf("http_transport_error: %s",
                        conditionMessage(e))))
  }
  http_snap <- if (isTRUE(http$ok)) http$snapshot else NULL

  transports <- list(
    snmp = list(ok = isTRUE(snmp$ok),
                error = if (isTRUE(snmp$ok)) NULL else
                  cops_or_dash(snmp$error, "unavailable"),
                latency_ms = snmp$latency_ms %||%
                  (snmp_snap$diagnostics %||% list())$latency_ms),
    http = if (is.null(http)) list(attempted = FALSE) else list(
      attempted = TRUE, ok = isTRUE(http$ok),
      family = cops_or_dash(http$family, ""),
      error = if (isTRUE(http$ok)) NULL else
        cops_or_dash(http$error, "unavailable"),
      latency_ms = http$latency_ms %||% 0))

  merged <- cops_infra_merge_snapshots(snmp_snap, http_snap)
  if (is.null(merged)) {
    return(list(ok = FALSE, error = "all_transports_failed",
                asset_id = cops_or_dash(
                  asset$asset_id %||% asset$hostname, ""),
                quality = "unavailable",
                snapshot = modifyList(
                  cops_snmp_failure_snapshot(
                    asset, cops_or_dash(asset$snmp_profile, "generic"),
                    sprintf("snmp: %s; http: %s",
                            cops_or_dash(transports$snmp$error, "?"),
                            cops_or_dash(transports$http$error,
                                         "not attempted"))),
                  list(diagnostics = list(
                    provider = "SNMP+HTTP",
                    transports = transports,
                    credential = cops_or_dash(
                      snmp$credential, "missing"))))))
  }
  merged$diagnostics$transports <- transports
  merged$diagnostics$credential <- cops_or_dash(
    (snmp_snap$diagnostics %||% list())$credential %||%
      snmp$credential, "missing")
  merged$diagnostics$last_poll <- format(
    Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  # A merged snapshot is a success only when real data exists — an SNMP
  # failure snapshot surviving the merge is still a failure.
  if (any(vapply(merged$metrics %||% list(), function(r)
    identical(r$quality, "good"), logical(1)))) {
    merged$ok <- TRUE
    return(merged)
  }
  merged$ok <- FALSE
  list(ok = FALSE,
       error = sprintf("all_transports_failed: snmp(%s) http(%s)",
                       cops_or_dash(transports$snmp$error, "?"),
                       cops_or_dash(transports$http$error,
                                    "not attempted")),
       asset_id = cops_or_dash(
         asset$asset_id %||% asset$hostname, ""),
       quality = "unavailable",
       profile = cops_or_dash(merged$profile, "generic"),
       snapshot = merged)
}
