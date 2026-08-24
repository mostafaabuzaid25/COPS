# =============================================================================
# report.R — Data Center Report builder and HTML renderer.
#
# Uses the cached COPS snapshot (data$nodes, data$racks, data$meta) only.
# Never recollects or runs infrastructure commands.
# =============================================================================

if (!exists("ksl_sel_lookup", mode = "function")) {
  source("R/sel_library.R")
}
if (!exists("ksl_report_render", mode = "function")) {
  source("R/report_render.R")
}

# -----------------------------------------------------------------------------
# Safe extraction helpers
# -----------------------------------------------------------------------------

ksl_rep_or <- function(x, default = "\u2014") {
  if (is.null(x) || length(x) == 0L) return(default)
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) default else trimws(v)
}

ksl_rep_num <- function(x, default = NA_real_) {
  if (is.null(x)) return(default)
  v <- suppressWarnings(as.numeric(x[1L]))
  if (is.na(v) || !is.finite(v)) default else v
}

ksl_rep_data_frame <- function(n, template) {
  # template: list(col = function(row))
  cols <- lapply(names(template), function(nm) vapply(seq_len(n), function(i) template[[nm]](i), character(1)))
  if (n == 0L) {
    df <- as.data.frame(lapply(names(template), function(nm) character(0)), stringsAsFactors = FALSE)
    names(df) <- names(template)
    return(df)
  }
  df <- as.data.frame(cols, stringsAsFactors = FALSE)
  names(df) <- names(template)
  df
}

ksl_rep_table <- function(df, id = "", caption = "") {
  if (is.null(df) || nrow(df) == 0L) {
    return(paste0("<p class=\"ksl-report-empty\">No data.</p>"))
  }
  ths <- paste0("<th>", htmltools::htmlEscape(names(df)), "</th>", collapse = "")
  ths <- paste0("<tr>", ths, "</tr>")
  cells <- lapply(df, function(col) htmltools::htmlEscape(as.character(col)))
  rows <- do.call(paste0, c(list("<tr>"), lapply(cells, function(col) paste0("<td>", col, "</td>")), list("</tr>")))
  paste0(
    if (nzchar(caption)) paste0("<caption>", htmltools::htmlEscape(caption), "</caption>") else "",
    "<table class=\"ksl-report-table\" id=\"", id, "\">\n",
    ths, "\n",
    paste(rows, collapse = "\n"),
    "\n</table>"
  )
}

ksl_rep_html_section <- function(title, id, content, summary = "") {
  paste0(
    "<section class=\"ksl-report-section\" id=\"", id, "\">\n",
    "<h2>", htmltools::htmlEscape(title), "</h2>\n",
    if (nzchar(summary)) paste0("<p class=\"ksl-report-summary\">", htmltools::htmlEscape(summary), "</p>\n") else "",
    content,
    "\n</section>\n"
  )
}

# -----------------------------------------------------------------------------
# Builders for each report section
# -----------------------------------------------------------------------------

ksl_report_executive <- function(data, version = "1.0.0") {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  n <- length(nodes)

  power_on <- sum(vapply(nodes, function(nd) {
    p <- tolower(ksl_rep_or(nd$power, ""))
    if (p == "" && !is.null(nd$bmc) && !is.null(nd$bmc$power_state)) {
      p <- tolower(ksl_rep_or(nd$bmc$power_state, ""))
    }
    p == "on"
  }, integer(1)))
  power_off <- n - power_on

  ssh_reach <- sum(vapply(nodes, function(nd) tolower(ksl_rep_or(nd$ssh_status, "")) == "reachable", integer(1)))
  bmc_reach <- sum(vapply(nodes, function(nd) !is.null(nd$bmc) && tolower(ksl_rep_or(nd$bmc$status, "")) != "unreachable", integer(1)))

  sel_total <- sum(vapply(nodes, function(nd) as.integer(nd$sel$count %||% 0L), integer(1)))

  recs <- ksl_recommendations_build(data)
  sev <- vapply(recs, function(r) ksl_rep_or(r$severity, "INFORMATIONAL"), character(1))
  rec_counts <- as.list(table(factor(sev, levels = c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL"))))

  list(
    cops_version = version,
    generated_at = ksl_rep_or(data$meta$generated_at, format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")),
    environment = ksl_rep_or(Sys.getenv("KSL_ENV", "production"), "production"),
    total_nodes = n,
    online = power_on,
    offline = power_off,
    ssh_reachable = ssh_reach,
    bmc_reachable = bmc_reach,
    slurm_clusters = length(data$meta$clusters %||% list()),
    sel_total = sel_total,
    recommendations = rec_counts,
    recs = recs
  )
}

ksl_report_inventory <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  if (length(nodes) == 0L) return(data.frame())
  template <- list(
    Hostname     = function(i) names(nodes)[i],
    Rack         = function(i) ksl_rep_or(nodes[[i]]$rack, ""),
    RU           = function(i) ksl_rep_or(nodes[[i]]$ru, ""),
    Height       = function(i) ksl_rep_or(nodes[[i]]$height, ""),
    Cluster      = function(i) ksl_rep_or(nodes[[i]]$cluster, ""),
    Type         = function(i) ksl_rep_or(nodes[[i]]$type, ""),
    Vendor       = function(i) ksl_rep_or(nodes[[i]]$hardware$manufacturer, ""),
    Model        = function(i) ksl_rep_or(nodes[[i]]$hardware$model, ""),
    Serial       = function(i) ksl_rep_or(nodes[[i]]$hardware$serial, ""),
    BMC_IP       = function(i) ksl_rep_or(nodes[[i]]$bmc_ip, ""),
    Power        = function(i) ksl_rep_or(nodes[[i]]$power, ksl_rep_or(nodes[[i]]$bmc$power_state, "")),
    SSH          = function(i) ksl_rep_or(nodes[[i]]$ssh_status, ""),
    Slurm        = function(i) ksl_rep_or(nodes[[i]]$slurm$state, "")
  )
  ksl_rep_data_frame(length(nodes), template)
}

ksl_report_cpu <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  if (length(nodes) == 0L) return(data.frame())
  template <- list(
    Hostname     = function(i) names(nodes)[i],
    Vendor       = function(i) ksl_rep_or(nodes[[i]]$inventory$system$cpu_vendor, ksl_rep_or(nodes[[i]]$inventory$processors[[1]]$manufacturer, "")),
    Model        = function(i) ksl_rep_or(nodes[[i]]$inventory$system$cpu_model, ksl_rep_or(nodes[[i]]$inventory$processors[[1]]$version, "")),
    Sockets      = function(i) ksl_rep_or(nodes[[i]]$inventory$system$cpu_sockets, ""),
    Cores        = function(i) ksl_rep_or(nodes[[i]]$hardware$cpu_cores, ""),
    Threads      = function(i) ksl_rep_or(nodes[[i]]$inventory$system$cpu_threads, ""),
    Frequency_MHz = function(i) ksl_rep_or(nodes[[i]]$inventory$processors[[1]]$current_speed, ""),
    Util_Percent = function(i) ksl_rep_or(nodes[[i]]$os$cpu_pct$value, ""),
    Load1        = function(i) ksl_rep_or(nodes[[i]]$hardware$loadavg, "")
  )
  ksl_rep_data_frame(length(nodes), template)
}

ksl_report_memory <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  out <- list()
  for (nm in names(nodes)) {
    nd <- nodes[[nm]]
    dimms <- nd$inventory$memory
    if (is.null(dimms) || length(dimms) == 0L) {
      out[[length(out) + 1L]] <- list(Hostname = nm, Total_MB = ksl_rep_num(nd$hardware$memory_mb$value, NA), DIMM = 0,
                                      Size = "", Type = "", Speed = "", Manufacturer = "", Part = "", Serial = "", ECC = "")
      next
    }
    total <- ksl_rep_num(nd$hardware$memory_mb$value, NA)
    for (j in seq_along(dimms)) {
      d <- dimms[[j]]
      out[[length(out) + 1L]] <- list(
        Hostname = nm,
        Total_MB = total,
        DIMM = j,
        Size = ksl_rep_or(d$size, ""),
        Type = ksl_rep_or(d$type, ""),
        Speed = ksl_rep_or(d$speed, ""),
        Manufacturer = ksl_rep_or(d$manufacturer, ""),
        Part = ksl_rep_or(d$part_number, ""),
        Serial = ksl_rep_or(d$serial, ""),
        ECC = ksl_rep_or(d$ecc, "")
      )
    }
  }
  if (length(out) == 0L) return(data.frame())
  do.call(rbind, c(lapply(out, as.data.frame, stringsAsFactors = FALSE), list(make.row.names = FALSE)))
}

ksl_report_gpu <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  out <- list()
  for (nm in names(nodes)) {
    nd <- nodes[[nm]]
    if (isTRUE(nd$has_gpu) && !is.null(nd$gpu$devices) && length(nd$gpu$devices) > 0L) {
      for (j in seq_along(nd$gpu$devices)) {
        g <- nd$gpu$devices[[j]]
        out[[length(out) + 1L]] <- list(
          Hostname = nm,
          Index = ksl_rep_or(g$index, ""),
          Model = ksl_rep_or(g$model, ksl_rep_or(nd$gpu$model, "")),
          PCIe = ksl_rep_or(g$pcie, ""),
          VRAM_MB = ksl_rep_or(g$memory_total_mb, ""),
          Util = ksl_rep_or(g$utilization, ""),
          Mem_Util = ksl_rep_or(g$memory_utilization, ""),
          Temp_C = ksl_rep_or(g$temperature, ""),
          Power_W = ksl_rep_or(g$power, ""),
          Driver = ksl_rep_or(nd$gpu$driver_version, "")
        )
      }
    }
  }
  if (length(out) == 0L) return(data.frame())
  do.call(rbind, c(lapply(out, as.data.frame, stringsAsFactors = FALSE), list(make.row.names = FALSE)))
}

ksl_report_storage <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  out <- list()
  for (nm in names(nodes)) {
    nd <- nodes[[nm]]
    if (!is.null(nd$filesystems) && length(nd$filesystems) > 0L) {
      for (fs in nd$filesystems) {
        out[[length(out) + 1L]] <- list(
          Hostname = nm,
          Filesystem = ksl_rep_or(fs$filesystem, ""),
          Mount = ksl_rep_or(fs$mount, ""),
          Size_GB = ksl_rep_num(fs$size_gb, NA),
          Used_GB = ksl_rep_num(fs$used_gb, NA),
          Available_GB = ksl_rep_num(fs$available_gb, NA),
          Used_Percent = ksl_rep_num(fs$used_percent, NA)
        )
      }
    }
  }
  if (length(out) == 0L) return(data.frame())
  do.call(rbind, c(lapply(out, as.data.frame, stringsAsFactors = FALSE), list(make.row.names = FALSE)))
}

ksl_report_network <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  out <- list()
  for (nm in names(nodes)) {
    nd <- nodes[[nm]]
    nics <- nd$inventory$nics
    if (is.null(nics) || length(nics) == 0L) next
    for (nic in nics) {
      out[[length(out) + 1L]] <- list(
        Hostname = nm,
        Interface = ksl_rep_or(nic$name, ""),
        MAC = ksl_rep_or(nic$mac, ""),
        IPv4 = ksl_rep_or(paste(as.character(nic$ipv4), collapse = ", "), ""),
        IPv6 = ksl_rep_or(paste(as.character(nic$ipv6), collapse = ", "), ""),
        Gateway = ksl_rep_or(nic$gateway, ""),
        MTU = ksl_rep_or(nic$mtu, ""),
        Speed = ksl_rep_or(nic$speed, ""),
        Duplex = ksl_rep_or(nic$duplex, ""),
        Driver = ksl_rep_or(nic$driver, ""),
        State = ksl_rep_or(nic$state, "")
      )
    }
  }
  if (length(out) == 0L) return(data.frame())
  do.call(rbind, c(lapply(out, as.data.frame, stringsAsFactors = FALSE), list(make.row.names = FALSE)))
}

ksl_report_bmc <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  if (length(nodes) == 0L) return(data.frame())
  template <- list(
    Hostname      = function(i) names(nodes)[i],
    BMC_IP        = function(i) ksl_rep_or(nodes[[i]]$bmc_ip, ""),
    Power_State   = function(i) ksl_rep_or(nodes[[i]]$bmc$power_state, ksl_rep_or(nodes[[i]]$power, "")),
    Manufacturer  = function(i) ksl_rep_or(nodes[[i]]$bmc$fru$manufacturer, ""),
    Product       = function(i) ksl_rep_or(nodes[[i]]$bmc$fru$product_name, ""),
    Firmware      = function(i) ksl_rep_or(nodes[[i]]$bmc$mc_info$firmware, ""),
    Inlet_C       = function(i) ksl_rep_or(nodes[[i]]$bmc$inlet_temp_c$value, ""),
    CPU_Max_C     = function(i) ksl_rep_or(nodes[[i]]$bmc$cpu_temp_max_c$value, ""),
    Power_W       = function(i) ksl_rep_or(nodes[[i]]$bmc$power_w$value, "")
  )
  ksl_rep_data_frame(length(nodes), template)
}

ksl_report_slurm <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  if (length(nodes) == 0L) return(data.frame())
  template <- list(
    Hostname       = function(i) names(nodes)[i],
    Cluster        = function(i) ksl_rep_or(nodes[[i]]$cluster, ""),
    State          = function(i) ksl_rep_or(nodes[[i]]$slurm$state, ""),
    Reason         = function(i) ksl_rep_or(nodes[[i]]$slurm$reason, ""),
    Partitions     = function(i) ksl_rep_or(nodes[[i]]$slurm$partitions, ""),
    CPU_Total      = function(i) ksl_rep_or(nodes[[i]]$slurm$cpu_total, ""),
    CPU_Allocated  = function(i) ksl_rep_or(nodes[[i]]$slurm$cpu_allocated, ""),
    Mem_Total_MB   = function(i) ksl_rep_or(nodes[[i]]$slurm$memory_total_mb, ""),
    Mem_Free_MB    = function(i) ksl_rep_or(nodes[[i]]$slurm$memory_free_mb, ""),
    GRES           = function(i) ksl_rep_or(nodes[[i]]$slurm$gres, ""),
    Active_Jobs    = function(i) ksl_rep_or(nodes[[i]]$slurm$active_jobs, "")
  )
  ksl_rep_data_frame(length(nodes), template)
}

ksl_report_sel <- function(data) {
  nodes <- if (is.null(data$nodes)) list() else data$nodes
  out <- list()
  for (nm in names(nodes)) {
    nd <- nodes[[nm]]
    raw <- NULL
    if (!is.null(nd$sel) && !is.null(nd$sel$raw)) raw <- nd$sel$raw
    if (is.null(raw) || !nzchar(raw)) next
    lines <- strsplit(raw, "\n")[[1L]]
    for (ln in lines) {
      if (!nzchar(trimws(ln))) next
      parts <- strsplit(ln, "|", fixed = TRUE)[[1L]]
      parts <- c(parts, rep("", max(0L, 6L - length(parts))))
      info <- ksl_sel_lookup(trimws(parts[4L]), trimws(parts[5L]), trimws(parts[6L]))
      out[[length(out) + 1L]] <- list(
        Hostname = nm,
        ID = trimws(parts[1L]),
        Date = trimws(parts[2L]),
        Time = trimws(parts[3L]),
        Sensor = trimws(parts[4L]),
        Description = trimws(parts[5L]),
        State = trimws(parts[6L]),
        Severity = info$severity,
        Explanation = info$explanation
      )
    }
  }
  if (length(out) == 0L) return(data.frame())
  do.call(rbind, c(lapply(out, as.data.frame, stringsAsFactors = FALSE), list(make.row.names = FALSE)))
}

ksl_report_recommendations <- function(data) {
  recs <- ksl_recommendations_build(data)
  if (length(recs) == 0L) return(data.frame())
  do.call(rbind, c(lapply(recs, as.data.frame, stringsAsFactors = FALSE), list(make.row.names = FALSE)))
}

# -----------------------------------------------------------------------------
# Report assembly
# -----------------------------------------------------------------------------

ksl_report_build <- function(data, version = "1.0.0") {
  list(
    executive      = ksl_report_executive(data, version),
    inventory      = ksl_report_inventory(data),
    cpu            = ksl_report_cpu(data),
    memory         = ksl_report_memory(data),
    gpu            = ksl_report_gpu(data),
    storage        = ksl_report_storage(data),
    network        = ksl_report_network(data),
    bmc            = ksl_report_bmc(data),
    slurm          = ksl_report_slurm(data),
    sel            = ksl_report_sel(data),
    recommendations = ksl_report_recommendations(data)
  )
}

# -----------------------------------------------------------------------------
# HTML renderer
# -----------------------------------------------------------------------------

ksl_report_html <- function(report) {
  if (is.null(report) || is.list(report) && is.null(report$executive)) {
    return("<html><body><h1>No report data</h1></body></html>")
  }

  css <- "
    :root { --bg: #0d1117; --fg: #c9d1d9; --muted: #8b949e; --border: #30363d; --accent: #58a6ff; }
    body { font-family: monospace, ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; background: var(--bg); color: var(--fg); margin: 0; padding: 20px; }
    h1, h2 { color: #f0f6fc; border-bottom: 1px solid var(--border); padding-bottom: 8px; }
    h1 { font-size: 22px; }
    h2 { font-size: 18px; margin-top: 32px; }
    .ksl-report-header { margin-bottom: 20px; }
    .ksl-report-summary { color: var(--muted); }
    .ksl-report-table { border-collapse: collapse; width: 100%; margin: 12px 0; }
    .ksl-report-table th, .ksl-report-table td { border: 1px solid var(--border); padding: 6px 8px; text-align: left; font-size: 12px; }
    .ksl-report-table th { background: #161b22; color: var(--accent); }
    .ksl-report-table tr:nth-child(even) { background: #11161e; }
    .ksl-report-empty { color: var(--muted); font-style: italic; }
    .ksl-report-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 12px; margin: 16px 0; }
    .ksl-report-card { background: #161b22; border: 1px solid var(--border); border-radius: 4px; padding: 12px; }
    .ksl-report-card .value { font-size: 20px; color: var(--accent); }
    .ksl-report-card .label { color: var(--muted); font-size: 12px; }
    .ksl-report-severity-critical { color: #f85149; }
    .ksl-report-severity-high { color: #f0883e; }
    .ksl-report-severity-medium { color: #d29922; }
    .ksl-report-severity-low { color: #3fb950; }
    .ksl-report-provenance { color: var(--muted); font-size: 12px; margin-top: 40px; border-top: 1px solid var(--border); padding-top: 10px; }
  "

  exec <- report$executive
  exec_cards <- paste0(
    "<div class=\"ksl-report-grid\">\n",
    paste0(
      "<div class=\"ksl-report-card\"><div class=\"value\">", htmltools::htmlEscape(as.character(exec$total_nodes)), "</div><div class=\"label\">Total nodes</div></div>",
      "<div class=\"ksl-report-card\"><div class=\"value\">", htmltools::htmlEscape(as.character(exec$online)), "</div><div class=\"label\">Online</div></div>",
      "<div class=\"ksl-report-card\"><div class=\"value\">", htmltools::htmlEscape(as.character(exec$offline)), "</div><div class=\"label\">Offline / powered off</div></div>",
      "<div class=\"ksl-report-card\"><div class=\"value\">", htmltools::htmlEscape(as.character(exec$ssh_reachable)), "</div><div class=\"label\">SSH reachable</div></div>",
      "<div class=\"ksl-report-card\"><div class=\"value\">", htmltools::htmlEscape(as.character(exec$bmc_reachable)), "</div><div class=\"label\">BMC reachable</div></div>",
      "<div class=\"ksl-report-card\"><div class=\"value\">", htmltools::htmlEscape(as.character(exec$sel_total)), "</div><div class=\"label\">SEL records</div></div>",
      "<div class=\"ksl-report-card\"><div class=\"value\">", htmltools::htmlEscape(as.character(sum(unlist(exec$recommendations)))), "</div><div class=\"label\">Recommendations</div></div>",
      collapse = "\n"
    ),
    "</div>\n"
  )

  rec_html <- ksl_recommendations_html(exec$recs)

  sections <- c(
    ksl_rep_html_section("Executive Summary", "executive",
      paste0(
        "<div class=\"ksl-report-header\">\n",
        "<p><strong>COPS version:</strong> ", htmltools::htmlEscape(exec$cops_version), "</p>\n",
        "<p><strong>Generated at:</strong> ", htmltools::htmlEscape(exec$generated_at), "</p>\n",
        "<p><strong>Environment:</strong> ", htmltools::htmlEscape(exec$environment), "</p>\n",
        "</div>\n",
        exec_cards,
        "<h3>Recommendations by severity</h3>\n",
        ksl_rep_table(as.data.frame(exec$recommendations), id = "rec-summary")
      ),
      summary = "Top-level collection and health summary."
    ),
    ksl_rep_html_section("Inventory / Rack", "inventory", ksl_rep_table(report$inventory), summary = "All managed nodes with rack, cluster, and reachability."),
    ksl_rep_html_section("CPU", "cpu", ksl_rep_table(report$cpu), summary = "Per-node CPU information."),
    ksl_rep_html_section("Memory", "memory", ksl_rep_table(report$memory), summary = "Per-node memory totals and per-DIMM detail where available."),
    ksl_rep_html_section("GPU", "gpu", ksl_rep_table(report$gpu), summary = "GPU devices for nodes that expose them."),
    ksl_rep_html_section("Storage", "storage", ksl_rep_table(report$storage), summary = "Filesystems and usage."),
    ksl_rep_html_section("Network", "network", ksl_rep_table(report$network), summary = "Discovered interfaces and addresses."),
    ksl_rep_html_section("BMC", "bmc", ksl_rep_table(report$bmc), summary = "Out-of-band management and sensor summary."),
    ksl_rep_html_section("Slurm", "slurm", ksl_rep_table(report$slurm), summary = "Slurm state and resource allocation."),
    ksl_rep_html_section("SEL", "sel", ksl_rep_table(report$sel), summary = "System Event Log raw records parsed from IPMI."),
    ksl_rep_html_section("Recommendations", "recommendations", rec_html, summary = "Evidence-backed recommendations from the cached snapshot."),
    "<div class=\"ksl-report-provenance\">\n",
    "<p>Generated from the COPS normalized cache. No new collection was performed. Data source: ", htmltools::htmlEscape(exec$generated_at), "</p>\n",
    "</div>\n"
  )

  paste0(
    "<!DOCTYPE html>\n",
    "<html>\n<head>\n<meta charset=\"UTF-8\">\n",
    "<title>COPS Data Center Report</title>\n",
    "<style>", css, "</style>\n",
    "</head>\n<body>\n",
    "<h1>COPS Data Center Report</h1>\n",
    paste(sections, collapse = "\n"),
    "</body>\n</html>"
  )
}

# -----------------------------------------------------------------------------
# File writers
# -----------------------------------------------------------------------------

ksl_report_download <- function(data, file, version = "1.0.0") {
  ksl_report_render(data, file, version)
}
