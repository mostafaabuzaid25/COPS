# =============================================================================
# topology_ui.R — model-aware physical topology renderer for COPS
# =============================================================================
#
# Zero new R package dependencies: uses shiny + jsonlite already loaded by
# app.R. The catalog is data-driven (config/topologies.json) so topology work
# does not require changing the renderer.
#
# Selection invariant: exact/verified model family first. Never silently select
# a topology by rack height, GPU type, or generic 1U/2U/4U form factor.

.ksl_topology_cache <- new.env(parent = emptyenv())

ksl_topology_catalog_path <- function() {
  Sys.getenv("KSL_TOPOLOGY_CATALOG", "config/topologies.json")
}

ksl_topology_scalar <- function(x, default = "") {
  if (is.null(x) || length(x) == 0) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (is.null(x) || length(x) == 0) return(default)
  value <- x[[1]]
  if (is.null(value) || length(value) == 0 || is.na(value)) return(default)
  as.character(value)
}

ksl_topology_number <- function(x, default = NA_real_) {
  if (is.null(x) || length(x) == 0) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  value <- suppressWarnings(as.numeric(x[[1]]))
  if (!length(value) || !is.finite(value)) default else value
}

ksl_topology_load_catalog <- function(path = ksl_topology_catalog_path()) {
  if (!nzchar(path) || !file.exists(path)) {
    return(list(schema_version = 1, topologies = list(), error = sprintf("Catalog not found: %s", path)))
  }
  normalized <- normalizePath(path, winslash = "/", mustWork = TRUE)
  mtime <- file.info(normalized)$mtime
  if (identical(.ksl_topology_cache$path, normalized) &&
      identical(.ksl_topology_cache$mtime, mtime) &&
      !is.null(.ksl_topology_cache$data)) {
    return(.ksl_topology_cache$data)
  }
  data <- tryCatch(
    jsonlite::fromJSON(normalized, simplifyVector = FALSE),
    error = function(e) list(schema_version = 1, topologies = list(), error = conditionMessage(e))
  )
  .ksl_topology_cache$path <- normalized
  .ksl_topology_cache$mtime <- mtime
  .ksl_topology_cache$data <- data
  data
}

ksl_topology_normalize_text <- function(x) {
  x <- tolower(ksl_topology_scalar(x, ""))
  x <- gsub("[^a-z0-9]+", " ", x, perl = TRUE)
  trimws(gsub("\\s+", " ", x, perl = TRUE))
}

ksl_topology_identity_text <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  paste(
    ksl_topology_scalar(hw$manufacturer),
    ksl_topology_scalar(hw$model),
    ksl_topology_scalar(hw$board),
    ksl_topology_scalar(hw$board_model),
    sep = " | "
  )
}

ksl_topology_resolve <- function(node, catalog = ksl_topology_load_catalog()) {
  tops <- catalog$topologies
  if (is.null(tops) || length(tops) == 0) return(NULL)

  raw_identity <- tolower(ksl_topology_identity_text(node))
  model_norm <- ksl_topology_normalize_text(if (is.null(node$hardware)) NULL else node$hardware$model)
  best <- NULL
  best_score <- -Inf

  for (topology in tops) {
    score <- -Inf
    topology_model <- ksl_topology_normalize_text(topology$model)
    if (nzchar(model_norm) && nzchar(topology_model) && identical(model_norm, topology_model)) {
      score <- 100000 + nchar(topology_model)
    }
    pats <- if (is.null(topology$match$patterns)) list() else topology$match$patterns
    for (pattern in unlist(pats, use.names = FALSE)) {
      if (!nzchar(pattern)) next
      matched <- tryCatch(grepl(pattern, raw_identity, perl = TRUE, ignore.case = TRUE),
                          error = function(e) FALSE)
      if (isTRUE(matched)) score <- max(score, 1000 + nchar(pattern))
    }
    if (is.finite(score) && score > best_score) {
      best <- topology
      best_score <- score
    }
  }
  best
}

ksl_topology_zone_for_type <- function(type) {
  switch(tolower(ksl_topology_scalar(type)),
    drive = "storage", drivefield = "storage", storage = "storage", backplane = "storage",
    fan = "cooling",
    cpu = "compute", dimm = "compute", board = "compute", `board-grid` = "compute",
    motherboard = "compute", airshroud = "compute", sled = "compute",
    gpu = "accelerator", nvs = "accelerator",
    riser = "service", net = "service", sas = "service", expander = "service",
    psu = "power", pdb = "power",
    NULL)
}

ksl_topology_is_structure <- function(component) {
  type <- tolower(ksl_topology_scalar(component$type))
  id <- tolower(ksl_topology_scalar(component$id))
  label <- toupper(ksl_topology_scalar(component$label))
  if (identical(type, "zone")) return(TRUE)
  if (type %in% c("board", "motherboard", "airshroud")) return(TRUE)
  if (identical(type, "board-grid")) {
    # Multi-node chassis use board-grid as an actual sled card.
    return(!(grepl("^node", id) || grepl("NODE", label, fixed = TRUE)))
  }
  FALSE
}

ksl_topology_component_index <- function(component, prefix = NULL) {
  id <- tolower(ksl_topology_scalar(component$id))
  if (!is.null(prefix) && !startsWith(id, tolower(prefix))) return(NA_integer_)
  hit <- regmatches(id, regexpr("[0-9]+$", id, perl = TRUE))
  if (!length(hit) || !nzchar(hit)) return(NA_integer_)
  suppressWarnings(as.integer(hit))
}

ksl_topology_layout <- function(topology) {
  components <- if (is.null(topology$components)) list() else topology$components
  if (length(components) == 0) return(list(zones = list(), components = list()))

  zone_order <- c("storage", "cooling", "compute", "accelerator", "service", "power")
  zone_weights <- c(storage = 1.25, cooling = 0.85, compute = 2.65,
                    accelerator = 2.55, service = 1.05, power = 1.15)

  component_zone <- lapply(components, function(c) ksl_topology_zone_for_type(c$type))
  present <- zone_order[zone_order %in% unique(unlist(component_zone, use.names = FALSE))]
  if (length(present) == 0) return(list(zones = list(), components = list()))

  outer_left <- 2.0
  outer_right <- 98.0
  gap <- if (length(present) > 1) 1.8 else 0
  usable <- (outer_right - outer_left) - gap * (length(present) - 1)
  weights <- zone_weights[present]
  widths <- usable * weights / sum(weights)

  zones <- list()
  cursor <- outer_left
  for (i in seq_along(present)) {
    z <- present[[i]]
    zones[[z]] <- list(id = z, x = cursor, y = 5.5, w = widths[[i]], h = 89.0)
    cursor <- cursor + widths[[i]] + gap
  }

  mapped <- list()
  for (z in present) {
    idx <- which(vapply(component_zone, identical, logical(1), z))
    source <- components[idx]
    x1 <- min(vapply(source, function(c) ksl_topology_number(c$x, 0), numeric(1)))
    y1 <- min(vapply(source, function(c) ksl_topology_number(c$y, 0), numeric(1)))
    x2 <- max(vapply(source, function(c) ksl_topology_number(c$x, 0) + ksl_topology_number(c$w, 1), numeric(1)))
    y2 <- max(vapply(source, function(c) ksl_topology_number(c$y, 0) + ksl_topology_number(c$h, 1), numeric(1)))
    span_x <- max(1, x2 - x1)
    span_y <- max(1, y2 - y1)
    lane <- zones[[z]]
    pad_x <- min(2.0, lane$w * 0.06)
    pad_top <- 10.0
    pad_bottom <- 3.5
    inner_x <- lane$x + pad_x
    inner_w <- max(1, lane$w - pad_x * 2)
    inner_y <- lane$y + pad_top
    inner_h <- max(1, lane$h - pad_top - pad_bottom)

    for (c in source) {
      if (ksl_topology_is_structure(c)) next
      cx <- ksl_topology_number(c$x, x1)
      cy <- ksl_topology_number(c$y, y1)
      cw <- ksl_topology_number(c$w, 5)
      ch <- ksl_topology_number(c$h, 8)
      nx <- inner_x + ((cx - x1) / span_x) * inner_w
      ny <- inner_y + ((cy - y1) / span_y) * inner_h
      nw <- max(2.2, (cw / span_x) * inner_w)
      nh <- max(4.0, (ch / span_y) * inner_h)
      nw <- min(nw, lane$x + lane$w - pad_x - nx)
      nh <- min(nh, lane$y + lane$h - pad_bottom - ny)
      c$zone <- z
      c$layout <- list(x = nx, y = ny, w = max(1.5, nw), h = max(2.8, nh))
      mapped[[length(mapped) + 1]] <- c
    }
  }
  list(zones = zones, components = mapped)
}

ksl_topology_find_component <- function(components, prefix, index = NA_integer_) {
  ids <- vapply(components, function(c) tolower(ksl_topology_scalar(c$id)), character(1))
  if (is.finite(index)) {
    exact <- paste0(tolower(prefix), index)
    hit <- which(ids == exact)
    if (length(hit)) return(components[[hit[[1]]]]$id)
  }
  hit <- which(startsWith(ids, tolower(prefix)))
  if (length(hit)) components[[hit[[1]]]]$id else NULL
}

ksl_topology_sensor_target <- function(sensor_name, components) {
  name <- tolower(ksl_topology_scalar(sensor_name))
  if (!nzchar(name)) return(NULL)
  extract_index <- function(text) {
    hit <- regmatches(text, regexpr("[0-9]+", text, perl = TRUE))
    if (!length(hit) || !nzchar(hit)) NA_integer_ else suppressWarnings(as.integer(hit))
  }
  idx <- extract_index(name)
  if (grepl("nvs|nvswitch|nv switch", name, perl = TRUE)) return(ksl_topology_find_component(components, "nvs", idx))
  if (grepl("gpu", name, fixed = TRUE)) return(ksl_topology_find_component(components, "gpu", idx))
  if (grepl("cpu|processor|proc", name, perl = TRUE)) return(ksl_topology_find_component(components, "cpu", idx))
  if (grepl("dimm|memory", name, perl = TRUE)) return(ksl_topology_find_component(components, "dimm", NA_integer_))
  if (grepl("nvme|u\\.2|ssd|hdd|drive|backplane", name, perl = TRUE)) {
    target <- ksl_topology_find_component(components, "nvme", idx)
    if (!is.null(target)) return(target)
    target <- ksl_topology_find_component(components, "drive", idx)
    if (!is.null(target)) return(target)
    return(ksl_topology_find_component(components, "front", NA_integer_))
  }
  if (grepl("psu|power supply", name, perl = TRUE)) return(ksl_topology_find_component(components, "psu", idx))
  if (grepl("pdb|power distribution|hsc", name, perl = TRUE)) return(ksl_topology_find_component(components, "pdb", idx))
  if (grepl("plx|pcie", name, perl = TRUE)) return(ksl_topology_find_component(components, "riser", idx))
  NULL
}

ksl_topology_state <- function(node, layout) {
  state <- list()
  for (c in layout$components) state[[ksl_topology_scalar(c$id)]] <- list()
  unmapped <- 0L

  # Map normalized BMC temperature sensors by their real sensor names.
  temps <- if (is.null(node$bmc$temperatures)) list() else node$bmc$temperatures
  for (t in temps) {
    name <- ksl_topology_scalar(if (!is.null(t$name)) t$name else t$sensor, "")
    value <- ksl_topology_number(t$value_c)
    if (!is.finite(value)) next
    target <- ksl_topology_sensor_target(name, layout$components)
    if (is.null(target) || is.null(state[[target]])) {
      if (!grepl("inlet|ambient", tolower(name), perl = TRUE)) unmapped <- unmapped + 1L
      next
    }
    if (is.null(state[[target]]$temp_c)) {
      state[[target]]$temp_c <- value
      state[[target]]$temp_source <- name
    }
  }

  # Fan sensors are ordered and mapped to the physical fan sequence.
  fans <- if (is.null(node$bmc$fans)) list() else node$bmc$fans
  fan_components <- Filter(function(c) identical(tolower(ksl_topology_scalar(c$type)), "fan"), layout$components)
  if (length(fans) && length(fan_components)) {
    fnames <- vapply(fans, function(f) ksl_topology_scalar(f$name, "Fan"), character(1))
    fans <- fans[order(fnames)]
    for (i in seq_len(min(length(fans), length(fan_components)))) {
      id <- ksl_topology_scalar(fan_components[[i]]$id)
      state[[id]]$rpm <- ksl_topology_number(fans[[i]]$rpm)
      state[[id]]$rpm_source <- ksl_topology_scalar(fans[[i]]$name, sprintf("Fan %d", i))
    }
  }

  # nvidia-smi telemetry maps by GPU index; no fake GPU topology fallback.
  devices <- if (is.null(node$gpu$devices)) list() else node$gpu$devices
  gpu_components <- Filter(function(c) identical(tolower(ksl_topology_scalar(c$type)), "gpu"), layout$components)
  for (c in gpu_components) {
    ci <- ksl_topology_component_index(c, "gpu")
    device <- NULL
    if (length(devices)) {
      for (d in devices) {
        di <- suppressWarnings(as.integer(ksl_topology_scalar(d$index, "")))
        if (is.finite(ci) && is.finite(di) && identical(ci, di)) { device <- d; break }
      }
      if (is.null(device) && is.finite(ci) && (ci + 1L) <= length(devices)) device <- devices[[ci + 1L]]
    }
    if (is.null(device)) next
    id <- ksl_topology_scalar(c$id)
    state[[id]]$temp_c <- ksl_topology_number(device$temperature_c, state[[id]]$temp_c)
    state[[id]]$util_pct <- ksl_topology_number(device$utilization_pct)
    state[[id]]$memory_pct <- ksl_topology_number(device$utilization_memory_pct)
    state[[id]]$power_w <- ksl_topology_number(device$power_w)
    state[[id]]$power_limit_w <- ksl_topology_number(device$power_limit_w)
    state[[id]]$fan_pct <- ksl_topology_number(device$fan_pct)
    state[[id]]$brand <- ksl_topology_scalar(device$brand, ksl_topology_scalar(node$gpu$model, "GPU"))
    state[[id]]$source <- "nvidia-smi"
  }

  list(components = state, unmapped_temperature_sensors = unmapped)
}

ksl_topology_temp_kind <- function(value, type) {
  if (!is.finite(value)) return("neutral")
  type <- tolower(ksl_topology_scalar(type))
  limits <- switch(type,
    gpu = c(70, 85), cpu = c(75, 90), drive = c(55, 70), drivefield = c(55, 70),
    storage = c(55, 70), dimm = c(70, 85), nvs = c(70, 85), c(65, 80))
  if (value >= limits[[2]]) "bad" else if (value >= limits[[1]]) "warn" else "good"
}

ksl_topology_fan_duration <- function(rpm) {
  if (!is.finite(rpm) || rpm <= 0) return(NULL)
  bounded <- max(2800, min(12000, rpm))
  sprintf("%.2fs", 1.70 - ((bounded - 2800) / (12000 - 2800)) * 1.30)
}

ksl_topology_zone_meta <- function(zone) {
  switch(zone,
    storage = list(title = "STORAGE", sub = "drives · backplane · media"),
    cooling = list(title = "COOLING", sub = "fan wall · airflow"),
    compute = list(title = "COMPUTE", sub = "cpu · dimm · board"),
    accelerator = list(title = "ACCELERATOR", sub = "gpu · nvswitch"),
    service = list(title = "SERVICE / I-O", sub = "riser · nic · sas"),
    power = list(title = "POWER", sub = "psu · distribution"),
    list(title = toupper(zone), sub = ""))
}

ksl_topology_component_summary <- function(component, state) {
  bits <- character(0)
  if (is.finite(ksl_topology_number(state$temp_c))) bits <- c(bits, sprintf("%.0f°C", ksl_topology_number(state$temp_c)))
  if (is.finite(ksl_topology_number(state$rpm))) bits <- c(bits, sprintf("%s RPM", format(round(ksl_topology_number(state$rpm)), big.mark = ",")))
  if (is.finite(ksl_topology_number(state$util_pct))) bits <- c(bits, sprintf("%.0f%%", ksl_topology_number(state$util_pct)))
  if (is.finite(ksl_topology_number(state$power_w))) bits <- c(bits, sprintf("%.0f W", ksl_topology_number(state$power_w)))
  paste(bits, collapse = " · ")
}

ksl_topology_render_gpu <- function(component, state) {
  temp <- ksl_topology_number(state$temp_c)
  util <- ksl_topology_number(state$util_pct)
  fan_pct <- ksl_topology_number(state$fan_pct)
  title <- paste(ksl_topology_scalar(component$label, "GPU"), ksl_topology_scalar(state$brand, ""))
  duration <- if (is.finite(fan_pct) && fan_pct > 0) sprintf("%.2fs", 3.0 - max(0, min(100, fan_pct)) / 100 * 2.2) else NULL
  shiny::div(class = "ksl-topology-gpu-inner",
    shiny::div(class = "ksl-topology-gpu-title", title),
    shiny::div(class = "ksl-topology-gpu-memory", lapply(seq_len(8), function(i) shiny::tags$i())),
    shiny::div(class = "ksl-topology-gpu-core",
      shiny::span(class = "name", "GPU"),
      shiny::span(class = "util", if (is.finite(util)) sprintf("%.0f%%", util) else "—"),
      shiny::span(class = paste("temp", paste0("tone-", ksl_topology_temp_kind(temp, "gpu"))),
                  if (is.finite(temp)) sprintf("%.0fC", temp) else "—")),
    shiny::div(class = "ksl-topology-mini-fan",
      shiny::div(class = "rotor", style = if (!is.null(duration)) sprintf("--fan-duration:%s", duration) else NULL,
        shiny::tags$i(class = "blade b1"), shiny::tags$i(class = "blade b2"), shiny::tags$i(class = "blade b3"), shiny::tags$i(class = "hub"))),
    shiny::div(class = "ksl-topology-gold-contacts", lapply(seq_len(6), function(i) shiny::tags$i()))
  )
}

ksl_topology_render_drivefield <- function(component) {
  rows <- suppressWarnings(as.integer(ksl_topology_scalar(component$rows, "4")))
  cols <- suppressWarnings(as.integer(ksl_topology_scalar(component$cols, "6")))
  if (!is.finite(rows) || rows < 1) rows <- 4L
  if (!is.finite(cols) || cols < 1) cols <- 6L
  count <- rows * cols
  shiny::div(class = "ksl-topology-drive-grid",
    style = sprintf("grid-template-columns:repeat(%d,minmax(0,1fr));grid-template-rows:repeat(%d,minmax(0,1fr));", cols, rows),
    lapply(seq_len(count), function(i) shiny::tags$i(class = "ksl-topology-drive-bay", title = sprintf("Bay %d", i))))
}

ksl_topology_render_component <- function(component, state, node_power = "unknown") {
  layout <- component$layout
  type <- tolower(ksl_topology_scalar(component$type, "unknown"))
  id <- ksl_topology_scalar(component$id, "component")
  label <- gsub("\\n", " ", ksl_topology_scalar(component$label, id), fixed = FALSE)
  reading <- ksl_topology_component_summary(component, state)
  temp <- ksl_topology_number(state$temp_c)
  tone <- ksl_topology_temp_kind(temp, type)
  classes <- paste("ksl-topology-component", paste0("type-", type), paste0("tone-", tone),
                   if (identical(node_power, "off")) "is-off" else "")
  style <- sprintf("left:%.3f%%;top:%.3f%%;width:%.3f%%;height:%.3f%%;",
                   layout$x, layout$y, layout$w, layout$h)

  body <- if (identical(type, "gpu")) {
    ksl_topology_render_gpu(component, state)
  } else if (identical(type, "fan")) {
    rpm <- ksl_topology_number(state$rpm)
    duration <- if (!identical(node_power, "off")) ksl_topology_fan_duration(rpm) else NULL
    shiny::tagList(
      shiny::div(class = "ksl-topology-fan-rotor",
        style = if (!is.null(duration)) sprintf("--fan-duration:%s", duration) else NULL,
        shiny::tags$i(class = "blade b1"), shiny::tags$i(class = "blade b2"),
        shiny::tags$i(class = "blade b3"), shiny::tags$i(class = "hub")),
      shiny::div(class = "ksl-topology-component-label", label),
      if (nzchar(reading)) shiny::div(class = "ksl-topology-component-reading", reading) else NULL)
  } else if (identical(type, "drivefield")) {
    shiny::tagList(
      ksl_topology_render_drivefield(component),
      shiny::div(class = "ksl-topology-component-label overlay", label),
      if (nzchar(reading)) shiny::div(class = "ksl-topology-component-reading overlay-reading", reading) else NULL)
  } else {
    shiny::tagList(
      shiny::div(class = "ksl-topology-component-label", label),
      if (nzchar(reading)) shiny::div(class = "ksl-topology-component-reading", reading) else NULL,
      if (type %in% c("riser", "net", "sas", "pdb"))
        shiny::div(class = "ksl-topology-contact-strip", lapply(seq_len(8), function(i) shiny::tags$i())) else NULL,
      if (identical(type, "psu")) shiny::div(class = "ksl-topology-psu-fan") else NULL)
  }

  shiny::div(class = classes, style = style, `data-component-id` = id,
             title = paste(c(label, if (nzchar(reading)) reading else NULL), collapse = " — "), body)
}

ksl_topology_zone_summary <- function(zone, layout, state) {
  ids <- vapply(Filter(function(c) identical(c$zone, zone), layout$components),
                function(c) ksl_topology_scalar(c$id), character(1))
  temps <- unlist(lapply(ids, function(id) ksl_topology_number(state$components[[id]]$temp_c)), use.names = FALSE)
  temps <- temps[is.finite(temps)]
  rpms <- unlist(lapply(ids, function(id) ksl_topology_number(state$components[[id]]$rpm)), use.names = FALSE)
  rpms <- rpms[is.finite(rpms)]
  utils <- unlist(lapply(ids, function(id) ksl_topology_number(state$components[[id]]$util_pct)), use.names = FALSE)
  utils <- utils[is.finite(utils)]
  bits <- character(0)
  if (length(temps)) bits <- c(bits, sprintf("max %.0f°C", max(temps)))
  if (length(rpms)) bits <- c(bits, sprintf("avg %s RPM", format(round(mean(rpms)), big.mark = ",")))
  if (length(utils)) bits <- c(bits, sprintf("avg %.0f%%", mean(utils)))
  paste(bits, collapse = " · ")
}

ksl_topology_render_zone <- function(zone, rect, layout, state) {
  meta <- ksl_topology_zone_meta(zone)
  summary <- ksl_topology_zone_summary(zone, layout, state)
  shiny::div(class = paste("ksl-topology-zone", paste0("zone-", zone)),
    style = sprintf("left:%.3f%%;top:%.3f%%;width:%.3f%%;height:%.3f%%;", rect$x, rect$y, rect$w, rect$h),
    shiny::div(class = "ksl-topology-zone-title", meta$title),
    shiny::div(class = "ksl-topology-zone-sub", if (nzchar(summary)) summary else meta$sub))
}

ksl_topology_unresolved <- function(node, catalog_error = NULL) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  shiny::div(class = "ksl-topology-unresolved",
    shiny::div(class = "ksl-topology-unresolved-title", "TOPOLOGY UNRESOLVED"),
    shiny::p("COPS will not substitute a generic chassis when the physical model is unknown."),
    shiny::div(class = "ksl-topology-unresolved-grid",
      shiny::span("Manufacturer"), shiny::strong(ksl_topology_scalar(hw$manufacturer, "—")),
      shiny::span("Model"), shiny::strong(ksl_topology_scalar(hw$model, "—")),
      shiny::span("Board"), shiny::strong(ksl_topology_scalar(hw$board_model, ksl_topology_scalar(hw$board, "—")))),
    if (!is.null(catalog_error)) shiny::p(class = "ksl-topology-error", catalog_error) else NULL)
}

#' Render the physical topology tab for one existing COPS node snapshot.
#'
#' This intentionally uses the same node snapshot as the rest of the drawer;
#' it does not start its own polling or infrastructure commands.
ksl_tab_topology <- function(node) {
  catalog <- ksl_topology_load_catalog()
  topology <- ksl_topology_resolve(node, catalog)
  if (is.null(topology)) return(ksl_topology_unresolved(node, catalog$error))

  layout <- ksl_topology_layout(topology)
  telemetry <- ksl_topology_state(node, layout)
  power <- tolower(ksl_topology_scalar(node$bmc$power_state, "unknown"))
  sources <- if (is.null(topology$sources)) list() else topology$sources
  source_link <- if (length(sources)) {
    shiny::tags$a(class = "ksl-topology-source", href = ksl_topology_scalar(sources[[1]]$url),
                  target = "_blank", rel = "noopener noreferrer", "manual source")
  } else NULL

  shiny::div(class = "ksl-topology-root",
    shiny::div(class = "ksl-topology-toolbar",
      shiny::div(
        shiny::div(class = "ksl-topology-model", sprintf("%s %s", ksl_topology_scalar(topology$vendor), ksl_topology_scalar(topology$model))),
        shiny::div(class = "ksl-topology-meta", sprintf("%s · %s · %s", ksl_topology_scalar(topology$id),
          ksl_topology_scalar(topology$form_factor), ksl_topology_scalar(topology$family)))),
      shiny::div(class = "ksl-topology-badges",
        shiny::span(class = paste("ksl-topology-badge", paste0("confidence-", tolower(ksl_topology_scalar(topology$confidence)))),
                    ksl_topology_scalar(topology$confidence)),
        shiny::span(class = "ksl-topology-badge", sprintf("%d components", length(layout$components))),
        if (telemetry$unmapped_temperature_sensors > 0)
          shiny::span(class = "ksl-topology-badge topology-warning",
                      sprintf("%d unmapped temp", telemetry$unmapped_temperature_sensors)) else NULL,
        source_link)),
    shiny::div(class = "ksl-topology-chassis",
      shiny::div(class = "ksl-topology-orientation rear", "REAR / I-O"),
      shiny::div(class = "ksl-topology-orientation internal", "INTERNAL TOPOLOGY"),
      lapply(names(layout$zones), function(z) ksl_topology_render_zone(z, layout$zones[[z]], layout, telemetry)),
      lapply(layout$components, function(c) {
        id <- ksl_topology_scalar(c$id)
        ksl_topology_render_component(c, telemetry$components[[id]], power)
      }),
      shiny::div(class = "ksl-topology-caption", "MANUAL-GROUNDED · MODEL-SPECIFIC · LIVE SENSOR OVERLAY")))
}
