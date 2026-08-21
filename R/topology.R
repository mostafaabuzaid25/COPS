# =============================================================================
# topology.R — interactive echarts4r hardware topology, to the core
#
# The topology is rendered as an ECharts force-directed graph:
#   - the chassis as the root
#   - CPU sockets and their individual cores
#   - memory, fans, PSUs, live temperatures, GPUs
#   - all values are live; sizes and tooltips show real metrics
# =============================================================================

ksl_topo_or <- function(x, y = "") {
  if (is.null(x) || length(x) == 0) return(y)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (length(x) == 0 || is.na(x[1])) return(y)
  trimws(as.character(x[1]))
}

ksl_topo_num <- function(x, default = 0) {
  if (is.null(x)) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  v <- suppressWarnings(as.numeric(x[1]))
  if (length(v) == 0 || is.na(v)) default else v
}

ksl_u_height <- function(model) {
  m <- tolower(gsub("\\s+", "", model, perl = TRUE))
  if (grepl("r430|r440|r450|r550|r630|r650|r660|r660xs|r6725|c4140", m)) return(1L)
  if (grepl("r730|r740|r760|r760xs|r760xa|r750|r7525|r740xd", m)) return(2L)
  if (grepl("xe9680|esc4000|dgxa100|dgx", m)) return(4L)
  1L
}

ksl_brand_color <- function(manufacturer, model = "") {
  man <- tolower(ksl_topo_or(manufacturer, ""))
  mod <- tolower(ksl_topo_or(model, ""))
  if (grepl("dell", man) || grepl("poweredge", mod)) return("#007DB8")
  if (grepl("supermicro", man) || grepl("supermicro|ssg-", mod)) return("#00A651")
  if (grepl("nvidia", man) || grepl("dgx", mod))     return("#76B900")
  if (grepl("asustek|asus", man) || grepl("esc4000", mod)) return("#00539B")
  "#6c757d"
}

# ---------------------------------------------------------------------------
# SDR / fan / PSU helpers
# ---------------------------------------------------------------------------

ksl_sdr_numeric <- function(raw, pattern, default = NA_real_) {
  if (is.null(raw) || !nzchar(as.character(raw[1]))) return(default)
  text <- as.character(raw[1])
  lines <- strsplit(text, "\n", fixed = TRUE)[[1]]
  hits <- grep(pattern, lines, perl = TRUE, value = TRUE)
  if (length(hits) == 0) return(default)
  parts <- strsplit(hits[1], "\\|", perl = TRUE)[[1]]
  if (length(parts) < 2) return(default)
  value <- trimws(parts[2])
  nums <- regmatches(value, gregexpr("[0-9]+\\.?[0-9]*", value, perl = TRUE))[[1]]
  if (length(nums) == 0) return(default)
  v <- suppressWarnings(as.numeric(nums[1]))
  if (length(v) && is.finite(v)) v else default
}

ksl_psu_info <- function(sdr_raw) {
  psus <- list()
  for (i in 1:6) {
    cur <- ksl_sdr_numeric(sdr_raw, paste0("^Current ", i, "\\s*\\|"))
    if (!is.finite(cur)) break
    vol <- ksl_sdr_numeric(sdr_raw, paste0("^Voltage ", i, "\\s*\\|"))
    pwr <- if (is.finite(cur) && is.finite(vol)) cur * vol else NA_real_
    psus[[i]] <- list(current_a = cur, voltage_v = vol, power_w = pwr)
  }
  if (length(psus) == 0) psus <- list(list(current_a = NA_real_, voltage_v = NA_real_, power_w = NA_real_))
  psus
}

ksl_fan_groups <- function(fans) {
  if (is.null(fans) || length(fans) == 0) return(NULL)
  groups <- list()
  for (f in fans) {
    nm <- ksl_topo_or(f$name, "")
    m <- regmatches(nm, regexec("Fan([0-9]+)([A-Z])", nm, perl = TRUE))[[1]]
    if (length(m) < 3) next
    idx <- as.integer(m[2])
    side <- m[3]
    if (is.na(idx)) next
    key <- as.character(idx)
    if (is.null(groups[[key]])) groups[[key]] <- list(idx = idx, a = NA_real_, b = NA_real_)
    v <- suppressWarnings(as.numeric(ksl_topo_or(f$rpm, NA)))
    if (side == "A") groups[[key]]$a <- v
    if (side == "B") groups[[key]]$b <- v
  }
  groups <- groups[!vapply(groups, is.null, logical(1))]
  if (length(groups) == 0) return(NULL)
  groups[order(vapply(groups, function(g) g$idx, integer(1)))]
}

ksl_server_counts <- function(node) {
  hw <- if (is.null(node$hardware)) list() else node$hardware
  sl <- if (is.null(node$slurm)) list() else node$slurm
  gp <- if (is.null(node$gpu)) list() else node$gpu
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  m <- tolower(ksl_topo_or(hw$model, ""))

  gpus <- if (isTRUE(sl$gpu_total > 0)) as.integer(sl$gpu_total) else 0L
  if (isTRUE(gp$count > 0) && gpus == 0L) gpus <- as.integer(gp$count)

  fan_groups <- ksl_fan_groups(bmc$fans)
  n_fans <- if (!is.null(fan_groups)) length(fan_groups) else 6L

  psu_info <- ksl_psu_info(if (is.null(bmc$sdr)) "" else bmc$sdr$raw)
  n_psu <- length(psu_info)

  cpus <- 1L
  dimms <- 8L
  drives <- 4L

  if (grepl("r430|r440|r450|r550|r650|r660|r660xs|r6725", m)) {
    cpus <- if (grepl("r550|r650|r660", m)) 2L else 1L
    dimms <- if (cpus == 2) 16L else 8L
    n_fans <- if (grepl("r450", m)) 7L else n_fans
  } else if (grepl("r730|r740|r740xd|r750|r760xs|r760xa|r7525", m)) {
    cpus <- 2L
    dimms <- if (grepl("r760", m)) 24L else 16L
    drives <- if (grepl("r740xd|r750|r760xs", m)) 8L else 4L
    n_fans <- if (grepl("r760", m)) 6L else 7L
  } else if (grepl("xe9680|dgx|esc4000|c4140", m)) {
    cpus <- 2L
    dimms <- 32L
    drives <- if (grepl("xe9680|dgx", m)) 4L else 8L
    if (gpus == 0L) gpus <- if (grepl("c4140", m)) 4L else 8L
  }

  if (!is.null(hw$cpu_sockets) && is.numeric(hw$cpu_sockets) && hw$cpu_sockets > 0)
    cpus <- as.integer(hw$cpu_sockets)

  list(u = ksl_u_height(hw$model), cpus = cpus, dimms = dimms, drives = drives,
       fans = n_fans, fan_groups = fan_groups, psus = n_psu, psu_info = psu_info,
       gpus = gpus)
}

# ---------------------------------------------------------------------------
# ECharts graph builder
# ---------------------------------------------------------------------------

ksl_build_echarts_topology <- function(node) {
  if (is.null(node) || is.null(node$hardware)) return(NULL)

  hw <- node$hardware
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  cts <- ksl_server_counts(node)

  man <- ksl_topo_or(hw$manufacturer, "")
  mod <- ksl_topo_or(hw$model, "model")
  root <- if (nzchar(man)) paste(man, mod) else mod
  brand <- ksl_brand_color(hw$manufacturer, hw$model)

  nodes <- data.frame(name = character(), value = numeric(),
                      category = character(), symbolSize = numeric(),
                      title = character(), stringsAsFactors = FALSE)
  links <- data.frame(source = character(), target = character(),
                      stringsAsFactors = FALSE)

  add_node <- function(n, v, cat, size, tooltip = n) {
    if (n %in% nodes$name) return(n)
    nodes <<- rbind(nodes,
                    data.frame(name = n, value = as.numeric(v), category = cat,
                               symbolSize = as.numeric(size), title = tooltip,
                               stringsAsFactors = FALSE))
    n
  }
  add_link <- function(s, t) {
    if (s == t) return()
    links <<- rbind(links, data.frame(source = s, target = t, stringsAsFactors = FALSE))
  }

  # Root
  add_node(root, 1, "root", 28, root)

  # CPUs and cores
  n_cpu <- if (is.null(cts$cpus) || is.na(cts$cpus) || cts$cpus < 1) 1L else as.integer(cts$cpus)
  n_cores <- suppressWarnings(as.integer(hw$cpu_cores))
  if (is.null(n_cores) || is.na(n_cores) || n_cores < 1) n_cores <- n_cpu
  cpu_temp <- ksl_topo_num(bmc$cpu_temp_max_c, NA_real_)
  if (!is.finite(cpu_temp)) cpu_temp <- ksl_sdr_numeric(if (is.null(bmc$sdr)) "" else bmc$sdr$raw, "^Temp\\s*\\|")
  if (!is.finite(cpu_temp)) cpu_temp <- 0
  per <- max(1, floor(n_cores / n_cpu))

  for (i in seq_len(n_cpu)) {
    cpu <- paste0("CPU", i)
    add_node(cpu, round(cpu_temp, 0), "cpu", 22,
             sprintf("%s (%.0f C, %d cores)", cpu, cpu_temp, per))
    add_link(root, cpu)
    for (j in seq_len(per)) {
      core <- paste0(cpu, " Core ", j)
      add_node(core, j, "core", 6, core)
      add_link(cpu, core)
    }
  }

  # Memory
  mem_mb <- ksl_topo_num(hw$memory_mb$total, NA_real_)
  if (is.finite(mem_mb) && mem_mb > 0) {
    add_node("Memory", round(mem_mb / 1024, 1), "memory", 18,
             sprintf("Memory %.1f GB", mem_mb / 1024))
    add_link(root, "Memory")
  }

  # Fans
  fan_groups <- cts$fan_groups
  if (is.null(fan_groups) || length(fan_groups) == 0) {
    fan_groups <- lapply(seq_len(max(1, cts$fans)),
                         function(i) list(idx = i, a = NA_real_, b = NA_real_))
  }
  for (g in fan_groups) {
    rpm <- if (is.finite(g$a)) g$a else if (is.finite(g$b)) g$b else 0
    fan <- paste0("Fan", g$idx)
    tip <- if (is.finite(g$a) && is.finite(g$b))
             sprintf("%s A:%.0f / B:%.0f RPM", fan, g$a, g$b)
           else if (is.finite(rpm)) sprintf("%s %.0f RPM", fan, rpm)
           else fan
    add_node(fan, rpm, "fan", 12 + min(rpm / 1000, 18), tip)
    add_link(root, fan)
  }

  # PSUs
  psu_info <- cts$psu_info
  if (length(psu_info) == 0) psu_info <- list(list(current_a = NA, voltage_v = NA, power_w = NA))
  for (i in seq_along(psu_info)) {
    p <- psu_info[[i]]
    psu <- paste0("PSU", i)
    pw <- if (is.finite(p$power_w)) p$power_w else 0
    tip <- if (is.finite(p$current_a) && is.finite(p$voltage_v))
             sprintf("%s %.1f W (%.1f A / %.0f V)", psu, pw, p$current_a, p$voltage_v)
           else sprintf("%s %.1f W", psu, pw)
    add_node(psu, pw, "psu", 18, tip)
    add_link(root, psu)
  }

  # Temperatures
  temps <- if (is.null(bmc$temperatures)) list() else bmc$temperatures
  for (t in temps) {
    nm <- ksl_topo_or(t$name, "")
    if (!nzchar(nm)) next
    val <- ksl_topo_num(t$value_c, NA_real_)
    if (!is.finite(val)) next
    safe <- paste0("T: ", nm)
    add_node(safe, round(val, 1), "temp", 14, sprintf("%s %.1f C", safe, val))
    add_link(root, safe)
  }

  # GPUs
  n_gpu <- if (is.null(cts$gpus) || is.na(cts$gpus) || cts$gpus < 1) 0L else as.integer(cts$gpus)
  if (n_gpu > 0) {
    for (i in seq_len(n_gpu)) {
      temp <- NA_real_
      if (!is.null(node$gpu$devices) && i <= length(node$gpu$devices)) {
        temp <- ksl_topo_num(node$gpu$devices[[i]]$temperature_c, NA_real_)
      }
      gpu <- paste0("GPU", i)
      tip <- if (is.finite(temp)) sprintf("%s %.0f C", gpu, temp) else gpu
      add_node(gpu, round(temp, 0), "gpu", 18, tip)
      add_link(root, gpu)
    }
  }

  if (nrow(nodes) < 2) return(NULL)

  # Color palette maps to the factor levels below
  nodes$category <- factor(nodes$category,
                           levels = c("root", "cpu", "core", "memory", "fan",
                                      "psu", "temp", "gpu"))
  palette <- c("#6c757d", brand, "#58a6ff", "#3fb950",
               "#79c0ff", "#f0883e", "#f85149", "#a371f7")

  # Fallback if echarts4r is not installed
  if (!requireNamespace("echarts4r", quietly = TRUE)) return(NULL)

  echarts4r::e_charts(data.frame()) |>
    echarts4r::e_graph(layout = "force", name = root,
                       roam = TRUE,
                       force = list(repulsion = 800,
                                    edgeLength = c(30, 120),
                                    gravity = 0.1),
                       lineStyle = list(curveness = 0.1,
                                        color = "#8b949e")) |>
    echarts4r::e_graph_nodes(nodes, name, value, symbolSize, category) |>
    echarts4r::e_graph_edges(links, source, target) |>
    echarts4r::e_color(palette) |>
    echarts4r::e_title(text = root, subtext = "force-directed hardware topology",
                       left = "center", top = 10,
                       textStyle = list(color = "#c9d1d9"),
                       subtextStyle = list(color = "#8b949e")) |>
    echarts4r::e_tooltip(trigger = "item",
                         formatter = htmlwidgets::JS("function(params){ return params.data.title || (params.name + ': ' + params.value); }")) |>
    echarts4r::e_legend(orient = "horizontal", bottom = 5,
                        textStyle = list(color = "#c9d1d9")) |>
    echarts4r::e_theme("dark")
}

#' Topology tab for the node drawer
ksl_tab_topology <- function(node) {
  if (is.null(node) || is.null(node$hardware)) {
    return(shiny::div(class = "ksl-empty",
                      shiny::strong("No hardware data for topology.")))
  }
  if (!requireNamespace("echarts4r", quietly = TRUE)) {
    return(shiny::div(class = "ksl-empty",
                      shiny::strong("echarts4r is not installed.")))
  }
  shiny::div(
    class = "ksl-topology-panel",
    echarts4r::echarts4rOutput("node_topology_chart", height = "600px")
  )
}
