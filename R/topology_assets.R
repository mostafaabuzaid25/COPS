# =============================================================================
# topology_assets.R — asset-pack driven server topology
# =============================================================================
#
# Uses the SVG component library in www/topology/components/ as the visual
# foundation for the Node Drawer Topology tab.
#
# Design rules from the user request:
#   - White background inside the chassis so live plotting is clear.
#   - Fan wall placed after the drive bay (front area), not only at the rear.
#   - Component labels/text must remain readable.
# =============================================================================

KSL_TOPOLOGY_ASSET_DIR <- file.path(getwd(), "www", "topology", "components")

# Map internal component names to asset filenames.
KSL_TOPOLOGY_ASSET_FILES <- list(
  cpu          = "cpu.svg",
  gpu          = "gpu.svg",
  memory       = "memory_dimm.svg",
  dimm         = "memory_dimm.svg",
  fan          = "fan.svg",
  psu          = "psu.svg",
  nic          = "nic.svg",
  storage      = "storage_drive.svg",
  drive        = "storage_drive.svg",
  bmc          = "bmc.svg",
  motherboard  = "motherboard.svg",
  pcie_riser   = "pcie_riser.svg"
)

# Known root id prefixes inside each asset.
KSL_TOPOLOGY_ASSET_PREFIXES <- list(
  cpu          = "cpu-1",
  gpu          = "gpu-1",
  memory       = "dimm-a1",
  dimm         = "dimm-a1",
  fan          = "fan-1",
  psu          = "psu-1",
  nic          = "nic-1",
  storage      = "storage-bay-1",
  drive        = "storage-bay-1",
  bmc          = "bmc-1",
  motherboard  = "motherboard-1",
  pcie_riser   = "pcie-riser-1"
)

# Cache raw asset bodies so files are not re-read for every instance.
KSL_TOPOLOGY_ASSET_CACHE <- new.env(parent = emptyenv())

#' Read and cache an asset SVG, returning the content and natural size.
ksl_asset_read <- function(type) {
  if (exists(type, envir = KSL_TOPOLOGY_ASSET_CACHE)) {
    return(get(type, envir = KSL_TOPOLOGY_ASSET_CACHE))
  }
  fname <- KSL_TOPOLOGY_ASSET_FILES[[type]]
  if (is.null(fname)) return(NULL)
  path <- file.path(KSL_TOPOLOGY_ASSET_DIR, fname)
  if (!file.exists(path)) return(NULL)

  raw <- paste(readLines(path, warn = FALSE), collapse = "\n")

  # Natural width/height from viewBox or width/height attributes.
  view <- regmatches(raw, regexec('viewBox="\\s*([0-9.]+)\\s+([0-9.]+)\\s+([0-9.]+)\\s+([0-9.]+)"', raw, perl = TRUE))[[1]]
  if (length(view) >= 5) {
    w <- as.numeric(view[3])
    h <- as.numeric(view[4])
  } else {
    wh <- regmatches(raw, regexec('width="([0-9.]+)"[^>]*height="([0-9.]+)"', raw, perl = TRUE))[[1]]
    w <- as.numeric(wh[2])
    h <- as.numeric(wh[3])
  }
  if (length(w) == 0 || is.na(w) || w <= 0) w <- 100
  if (length(h) == 0 || is.na(h) || h <= 0) h <- 100

  # Strip XML declaration, svg wrappers, defs, and background rect.
  body <- gsub("<\\?xml[^?]*\\?>", "", raw)
  body <- gsub("<svg[^>]*>", "", body)
  body <- gsub("</svg>", "", body)
  body <- gsub("<defs>.*?</defs>", "", body)
  body <- gsub('<rect[^>]*class="bg"[^>]*/>', "", body)

  prefix <- KSL_TOPOLOGY_ASSET_PREFIXES[[type]]
  if (is.null(prefix)) prefix <- type

  out <- list(body = body, width = w, height = h, prefix = prefix)
  assign(type, out, envir = KSL_TOPOLOGY_ASSET_CACHE)
  out
}

#' Extract the <defs> block once (styles + fan-symbol) for the master SVG.
ksl_asset_defs <- function() {
  path <- file.path(KSL_TOPOLOGY_ASSET_DIR, "cpu.svg")
  if (!file.exists(path)) return("")
  raw <- paste(readLines(path, warn = FALSE), collapse = "\n")
  m <- regmatches(raw, regexec("<defs>.*?</defs>", raw, perl = TRUE))[[1]]
  if (length(m) > 0) m[1] else ""
}

#' Return one component instance as raw SVG <g> markup.
#'
#' @param type     asset name (cpu, gpu, dimm, fan, psu, nic, storage, bmc, ...)
#' @param id       stable DOM id for this instance (e.g. "cpu-1")
#' @param x,y      top-left position in the topology
#' @param w,h      target width/height
#' @param uniform  if TRUE scale to the smaller of w/width and h/height
#'                 and centre the result; if FALSE stretch to fill.
ksl_asset_component <- function(type, id, x, y, w, h, uniform = TRUE,
                                data = list()) {
  asset <- ksl_asset_read(type)
  if (is.null(asset)) return("")

  body <- asset$body
  # Replace the asset's root id prefix and all derived child ids.
  if (nzchar(asset$prefix)) body <- gsub(asset$prefix, id, body, fixed = TRUE)

  # Replace generic placeholder text with discovered values.
  body <- ksl_asset_fill_text(body, type, data)

  sx <- w / asset$width
  sy <- h / asset$height
  if (isTRUE(uniform)) {
    s <- min(sx, sy)
    # Shift the scaled drawing so it is centred in the target box.
    dx <- (w - asset$width * s) / 2
    dy <- (h - asset$height * s) / 2
    x <- x + dx
    y <- y + dy
    sx <- s
    sy <- s
  }

  data_attrs <- vapply(names(data), function(nm) {
    v <- data[[nm]]
    if (is.null(v) || length(v) == 0 || !nzchar(as.character(v[1]))) ""
    else sprintf(' data-%s="%s"', nm, htmltools::htmlEscape(as.character(v[1]), attribute = TRUE))
  }, "")
  data_attrs <- paste(data_attrs, collapse = "")

  sprintf(
    '<g class="ksl-topo-asset ksl-topo-asset-%s"%s transform="translate(%s, %s) scale(%s, %s)">%s</g>',
    type, data_attrs, round(x, 2), round(y, 2), round(sx, 5), round(sy, 5), body)
}

#' Replace placeholder text inside an asset body with discovered values.
ksl_asset_fill_text <- function(body, type, data) {
  esc <- function(x) {
    if (is.null(x) || length(x) == 0 || !nzchar(as.character(x[1]))) return("")
    htmltools::htmlEscape(as.character(x[1]))
  }

  if (type == "cpu") {
    body <- gsub('>CPU<', paste0('>', esc(data$name), '<'), body, fixed = TRUE)
    body <- gsub('>Socketed processor<', paste0('>', esc(data$model), '<'), body, fixed = TRUE)
    body <- gsub('(Temp: )[0-9]+(\u00b0C)', paste0('\\1', esc(data$temp), '\\2'), body, perl = TRUE)
    body <- gsub('(Util: )[0-9]+(%)', paste0('\\1', esc(data$util), '\\2'), body, perl = TRUE)
    body <- gsub('data-temp="[^"]*"', paste0('data-temp="', esc(data$temp), '"'), body)
    body <- gsub('data-util="[^"]*"', paste0('data-util="', esc(data$util), '"'), body)
    body <- gsub('data-model="[^"]*"', paste0('data-model="', esc(data$model), '"'), body)
    body <- gsub('data-power="[^"]*"', paste0('data-power="', esc(data$power), '"'), body)
  } else if (type %in% c("dimm", "memory")) {
    body <- gsub('>DIMM / RAM<', paste0('>', esc(ifelse(nzchar(data$size), data$size, data$name)), '<'), body, fixed = TRUE)
  } else if (type == "gpu") {
    body <- gsub('>Accelerator card<', paste0('>', esc(data$model), '<'), body, fixed = TRUE)
    body <- gsub('(Temp: )[0-9]+(\u00b0C)', paste0('\\1', esc(data$temp), '\\2'), body, perl = TRUE)
    body <- gsub('(Util: )[0-9]+(%)', paste0('\\1', esc(data$util), '\\2'), body, perl = TRUE)
    body <- gsub('(VRAM: )[^<]+(<)', paste0('\\1', esc(data$memory), '\\2'), body, perl = TRUE)
    body <- gsub('data-memory="[^"]*"', paste0('data-memory="', esc(data$memory), '"'), body)
    body <- gsub('data-model="[^"]*"', paste0('data-model="', esc(data$model), '"'), body)
  } else if (type == "fan") {
    body <- gsub('>Cooling fan<', paste0('>', esc(data$name), '<'), body, fixed = TRUE)
    body <- gsub('(RPM: )[^<]+(<)', paste0('\\1', esc(data$rpm), '\\2'), body, perl = TRUE)
  } else if (type == "psu") {
    body <- gsub('>Output: 820W<', paste0('>', esc(data$output), '<'), body, fixed = TRUE)
    body <- gsub('>Health: OK<', paste0('>Health: ', esc(data$health), '<'), body, fixed = TRUE)
  } else if (type == "nic") {
    body <- gsub('(Link: )[^<]+(<)', paste0('\\1', esc(data$link), '\\2'), body, perl = TRUE)
    body <- gsub('(Speed: )[^<]+(<)', paste0('\\1', esc(data$speed), '\\2'), body, perl = TRUE)
    body <- gsub('>NIC / HBA<', paste0('>', esc(data$name), '<'), body, fixed = TRUE)
  } else if (type %in% c("storage", "drive")) {
    body <- gsub('>SSD / HDD<', paste0('>', esc(data$type), '<'), body, fixed = TRUE)
    body <- gsub('>Storage device<', paste0('>', esc(data$name), '<'), body, fixed = TRUE)
  } else if (type == "bmc") {
    body <- gsub('>BMC / iDRAC<', paste0('>', esc(data$name), '<'), body, fixed = TRUE)
    body <- gsub('>Remote management controller<', paste0('>', esc(data$ip), '<'), body, fixed = TRUE)
  }
  body
}

# --- layout ------------------------------------------------------------------

ksl_asset_brand <- function(inv) {
  man <- tolower(ksl_topology_or(inv$system$manufacturer, ""))
  mod <- tolower(ksl_topology_or(inv$system$product_name, ""))
  if (grepl("dell|poweredge", man) || grepl("poweredge", mod)) return("#007DB8")
  if (grepl("supermicro", man) || grepl("ssg-", mod)) return("#00A651")
  if (grepl("nvidia|dgx", man) || grepl("dgx", mod)) return("#76B900")
  "#64748b"
}

ksl_asset_u_height <- function(model) {
  m <- tolower(gsub("\\s+", "", as.character(model), perl = TRUE))
  if (!nzchar(m)) return(1L)
  if (grepl("r430|r440|r450|r550|r630|r650|r660|r660xs|r6725|c4140", m)) return(1L)
  if (grepl("r730|r740|r760|r760xs|r760xa|r750|r7525|r740xd", m)) return(2L)
  if (grepl("xe9680|esc4000|dgxa100|dgx", m)) return(4L)
  1L
}

#' Build an asset-driven topology SVG.
ksl_build_asset_svg <- function(node) {
  if (is.null(node)) return(shiny::tags$svg())
  inv <- ksl_normalize_inventory(node)

  n_cpu <- length(inv$processors)
  n_gpu <- length(inv$gpus)
  n_dimm <- length(inv$memory)
  n_drive <- length(inv$drives)
  n_psu <- length(inv$psus)
  n_fan <- length(inv$fans)
  n_nic <- length(inv$nics)

  model <- ksl_topology_or(inv$system$product_name,
                           ksl_topology_or(node$hardware$model, "Server"))
  u <- ksl_asset_u_height(model)
  brand <- ksl_asset_brand(inv)

  # Drive bay layout.
  drive_cols <- if (n_drive <= 4L) 1L else 2L
  drive_rows <- as.integer(ceiling(max(n_drive, 1L) / drive_cols))
  drive_w <- 70
  drive_h <- 95
  drive_gap <- 8
  drive_bay_w <- 25 + drive_cols * (drive_w + drive_gap)
  drive_bay_h <- 25 + drive_rows * (drive_h + drive_gap)

  # Fan wall placed after the drive bay (front, same column as drives or adjacent).
  fan_w <- 90
  fan_h <- 90
  fan_cols <- max(1L, as.integer(ceiling(n_fan / 2)))
  fan_rows <- as.integer(ceiling(n_fan / max(fan_cols, 1L)))
  fan_wall_w <- 25 + fan_cols * (fan_w + 8)
  fan_wall_h <- 25 + fan_rows * (fan_h + 8)

  # CPU / DIMM / Motherboard area.
  cpu_w <- 240
  cpu_h <- 180
  dimm_w <- 40
  dimm_h <- 160
  dimm_per_cpu <- if (n_cpu > 0) as.integer(ceiling(n_dimm / n_cpu)) else 0L
  dimm_cols <- min(max(dimm_per_cpu, 1L), 4L)
  dimm_bank_w <- 20 + dimm_cols * (dimm_w + 4)
  mb_pad <- 40
  mb_w <- max(2 * cpu_w + 2 * dimm_bank_w + 3 * mb_pad, 640)
  mb_h <- max(n_cpu, 1L) * (cpu_h + 40) + 40

  # GPU area.
  gpu_w <- 260
  gpu_h <- 170
  gpu_per_row <- max(1L, as.integer(floor((mb_w + 200) / (gpu_w + 20))))
  if (n_gpu > 0) gpu_per_row <- max(1L, as.integer(floor(900 / (gpu_w + 20))))
  gpu_rows <- if (n_gpu > 0) as.integer(ceiling(n_gpu / gpu_per_row)) else 0L

  # NIC area (below GPUs or standalone).
  nic_w <- 200
  nic_h <- 130
  nic_per_row <- max(1L, as.integer(floor(900 / (nic_w + 10))))
  nic_rows <- if (n_nic > 0) as.integer(ceiling(n_nic / nic_per_row)) else 0L

  # PSU area at the rear (bottom).
  psu_w <- 180
  psu_h <- 90
  psu_per_row <- max(1L, as.integer(floor(900 / (psu_w + 10))))
  psu_rows <- if (n_psu > 0) as.integer(ceiling(n_psu / psu_per_row)) else 0L

  # Overall canvas.  Front zones start at x=50.
  drive_right <- 50 + drive_bay_w
  fan_right <- if (n_fan > 0L) 50 + drive_bay_w + 20 + fan_wall_w else drive_right
  left_w <- max(drive_right, fan_right) + 30
  right_w <- max(mb_w + 40, 900)
  W <- max(80 + left_w + right_w, 1200)
  H <- 140 + max(drive_bay_h + fan_wall_h + 40, mb_h + 40) +
    gpu_rows * (gpu_h + 20) + nic_rows * (nic_h + 10) +
    psu_rows * (psu_h + 20)

  # Common top y for front zones and motherboard.
  front_y <- 60
  mb_x <- 80 + left_w
  mb_y <- front_y
  mb_rect_w <- right_w - 40
  mb_rect_h <- mb_h

  parts <- character(0)

  # Chassis outline with white interior.
  parts <- c(parts, sprintf(
    '<rect x="20" y="20" width="%d" height="%d" rx="22" class="panel" fill="#ffffff" stroke="%s" stroke-width="4"/>',
    W - 40, H - 40, brand))

  # Motherboard panel.
  parts <- c(parts, sprintf(
    '<rect x="%s" y="%s" width="%d" height="%d" rx="18" class="board"/>',
    mb_x, mb_y, mb_rect_w, mb_rect_h))

  # Drives.
  if (n_drive > 0) {
    dx0 <- 50
    dy0 <- front_y + 10
    for (i in seq_len(n_drive)) {
      r <- (i - 1L) %/% drive_cols
      c <- (i - 1L) %% drive_cols
      dx <- dx0 + c * (drive_w + drive_gap)
      dy <- dy0 + r * (drive_h + drive_gap)
      d <- inv$drives[[i]]
      data <- list(
        name = ksl_topology_or(d$model, paste0("Bay ", i)),
        type = ksl_topology_or(d$media_type, "drive"),
        health = ksl_topology_or(d$health, "ok")
      )
      parts <- c(parts, ksl_asset_component(
        "storage", paste0("storage-bay-", i), dx, dy, drive_w, drive_h,
        data = data))
    }
  }

  # Fan wall after (to the right of) the drive bay.
  if (n_fan > 0) {
    fx0 <- 50 + drive_bay_w + 20
    fy0 <- front_y + 10
    for (i in seq_len(n_fan)) {
      r <- (i - 1L) %/% fan_cols
      c <- (i - 1L) %% fan_cols
      fx <- fx0 + c * (fan_w + 8)
      fy <- fy0 + r * (fan_h + 8)
      f <- inv$fans[[i]]
      data <- list(name = ksl_topology_or(f$name, paste0("Fan ", i)),
                   rpm = as.character(round(ksl_or_num(f$rpm, 0))))
      parts <- c(parts, ksl_asset_component(
        "fan", paste0("fan-", i), fx, fy, fan_w, fan_h, data = data))
    }
  }

  # CPUs and DIMMs on motherboard.
  cpu_per_row <- 2L
  cpu_rows <- as.integer(ceiling(max(n_cpu, 1L) / cpu_per_row))
  for (i in seq_len(max(n_cpu, 1L))) {
    row <- (i - 1L) %/% cpu_per_row
    col <- (i - 1L) %% cpu_per_row
    p <- if (i <= n_cpu) inv$processors[[i]] else list()
    cores <- as.integer(ksl_or_num(p$physical_cores, 8))
    if (is.na(cores) || cores < 1) cores <- 8L
    cpu_label <- if (nzchar(ksl_topology_or(p$model, ""))) {
      paste(ksl_vendor_short(ksl_topology_or(p$manufacturer, "")),
            ksl_topology_or(p$model, "CPU"))
    } else "CPU"

    cx <- mb_x + 40 + col * (cpu_w + dimm_bank_w + 50)
    cy <- mb_y + 40 + row * (cpu_h + 60)

    temp <- ksl_or_num(p$temperature_c, ksl_or_num(p$current_temp, NA))
    util <- ksl_or_num(node$os$cpu_pct, 0)
    data <- list(
      name = paste0("CPU ", i),
      model = ksl_topology_or(p$model, cpu_label),
      temp = if (is.finite(temp)) as.character(round(temp)) else "",
      util = if (is.finite(util)) as.character(round(util)) else "",
      power = as.character(round(ksl_or_num(p$power_w, 0)))
    )
    parts <- c(parts, ksl_asset_component(
      "cpu", paste0("cpu-", i), cx, cy, cpu_w, cpu_h, data = data))

    if (n_dimm > 0 && n_cpu > 0) {
      per <- as.integer(ceiling(n_dimm / n_cpu))
      start <- (i - 1L) * per + 1L
      end <- min(i * per, n_dimm)
      if (start <= end) {
        socket_dimms <- inv$memory[start:end]
        dx0 <- cx + cpu_w + 20
        dy0 <- cy
        for (j in seq_along(socket_dimms)) {
          r <- (j - 1L) %/% dimm_cols
          c <- (j - 1L) %% dimm_cols
          dm <- socket_dimms[[j]]
          dx <- dx0 + c * (dimm_w + 4)
          dy <- dy0 + r * (dimm_h + 4)
          dsize <- if (is.finite(ksl_or_num(dm$size, 0))) paste0(round(ksl_or_num(dm$size, 0) / 1024, 1), " GB") else ""
          data <- list(
            name = ksl_topology_or(dm$locator, paste0("DIMM ", j)),
            size = dsize,
            health = if (isTRUE(dm$populated)) "ok" else "empty"
          )
          parts <- c(parts, ksl_asset_component(
            "dimm", paste0("dimm-", i, "-", j), dx, dy, dimm_w, dimm_h,
            data = data, uniform = FALSE))
        }
      }
    }
  }

  # BMC on the motherboard between/under CPUs.
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  bmc_x <- mb_x + mb_rect_w / 2 - 80
  bmc_y <- mb_y + mb_rect_h - 90
  bmc_ip <- ksl_topology_or(bmc$ip, ksl_topology_or(bmc$bmc_ip, ""))
  parts <- c(parts, ksl_asset_component(
    "bmc", "bmc-1", bmc_x, bmc_y, 160, 80,
    data = list(
      name = "BMC / iDRAC",
      ip = bmc_ip,
      health = ksl_topology_or(bmc$status, "ok"),
      status = ksl_topology_or(bmc$power_state, ksl_topology_or(bmc$status, "ok"))
    )))

  # PCIe/GPU zone below the motherboard.
  gpu_y <- mb_y + mb_rect_h + 30
  if (n_gpu > 0) {
    gpu_start_x <- mb_x + 20
    for (i in seq_len(n_gpu)) {
      row <- (i - 1L) %/% gpu_per_row
      col <- (i - 1L) %% gpu_per_row
      g <- inv$gpus[[i]]
      gx <- gpu_start_x + col * (gpu_w + 20)
      gy <- gpu_y + row * (gpu_h + 20)
      gname <- ksl_topology_or(g$name, paste0("GPU ", i))
      gbrand <- ksl_vendor_short(ksl_topology_or(g$brand, ""))
      gpu_label <- if (nzchar(gbrand) && !grepl(tolower(gbrand), tolower(gname), fixed = TRUE)) {
        paste(gbrand, gname)
      } else gname
      temp <- ksl_or_num(g$temperature_c, NA)
      util <- ksl_or_num(g$utilization_pct, 0)
      mem_total <- ksl_or_num(g$memory_total_gb, ksl_or_num(g$memory_total_mb, 0) / 1024)
      mem <- ksl_or_num(g$memory_used_gb, ksl_or_num(g$memory_used_mb, 0) / 1024)
      data <- list(
        name = gname,
        model = gpu_label,
        temp = if (is.finite(temp)) as.character(round(temp)) else "",
        util = if (is.finite(util)) as.character(round(util)) else "",
        memory = if (mem_total > 0) paste0(round(mem), "/", round(mem_total), " GB") else ""
      )
      parts <- c(parts, ksl_asset_component(
        "gpu", paste0("gpu-", i), gx, gy, gpu_w, gpu_h, data = data))
    }
  }

  # NICs below GPUs.
  nic_y <- gpu_y + gpu_rows * (gpu_h + 20) + 20
  if (n_nic > 0) {
    nic_start_x <- mb_x + 20
    for (i in seq_len(n_nic)) {
      row <- (i - 1L) %/% nic_per_row
      col <- (i - 1L) %% nic_per_row
      n <- inv$nics[[i]]
      nx <- nic_start_x + col * (nic_w + 10)
      ny <- nic_y + row * (nic_h + 10)
      data <- list(
        name = ksl_topology_or(n$name, paste0("NIC ", i)),
        speed = ksl_topology_or(n$speed, ""),
        link = ksl_topology_or(n$link, "up")
      )
      parts <- c(parts, ksl_asset_component(
        "nic", paste0("nic-", i), nx, ny, nic_w, nic_h, data = data))
    }
  }

  # PSUs at the rear (bottom).
  psu_y <- H - 140
  if (n_psu > 0) {
    psu_start_x <- 50
    for (i in seq_len(n_psu)) {
      row <- (i - 1L) %/% psu_per_row
      col <- (i - 1L) %% psu_per_row
      p <- inv$psus[[i]]
      pw <- ksl_or_num(p$power_w, 0)
      px <- psu_start_x + col * (psu_w + 10)
      py <- psu_y + row * (psu_h + 15)
      data <- list(
        name = paste0("PSU ", i),
        output = if (is.finite(pw)) paste0(round(pw), " W") else "",
        health = ksl_topology_or(p$health, "ok")
      )
      parts <- c(parts, ksl_asset_component(
        "psu", paste0("psu-", i), px, py, psu_w, psu_h, data = data))
    }
  }

  # Build the complete SVG.
  svg_content <- paste(
    sprintf('<svg xmlns="http://www.w3.org/2000/svg" width="100%%" height="100%%" viewBox="0 0 %d %d" preserveAspectRatio="xMidYMid meet" class="ksl-topology-svg-assets">', W, H),
    ksl_asset_defs(),
    paste(parts, collapse = "\n"),
    "</svg>",
    sep = "\n"
  )

  shiny::HTML(svg_content)
}

#' Header bar for the Topology tab.
ksl_asset_header <- function(inv, node) {
  model <- ksl_topology_or(inv$system$product_name,
                           ksl_topology_or(node$hardware$model, "Server"))
  n_cpu <- length(inv$processors)
  n_gpu <- length(inv$gpus)
  n_dimm <- length(inv$memory)
  n_drive <- length(inv$drives)
  n_psu <- length(inv$psus)
  n_fan <- length(inv$fans)
  bmc <- if (is.null(node$bmc)) list() else node$bmc
  pwr <- if (is.finite(ksl_or_num(bmc$power_total, NA))) paste0(round(bmc$power_total), " W") else "N/A"
  status <- paste0(
    "CPU: ", n_cpu,
    "  DIMM: ", n_dimm,
    "  FAN: ", n_fan,
    "  PSU: ", n_psu,
    "  DRIVES: ", n_drive,
    if (n_gpu > 0) paste0("  GPU: ", n_gpu) else "",
    "  Power: ", pwr,
    "  Source: SSH/BMC")
  shiny::div(class = "ksl-topology-header",
    shiny::strong(paste0(ksl_topology_or(inv$system$manufacturer, ""), " ", model), class = "ksl-topology-title"),
    shiny::div(class = "ksl-topology-subtitle", status))
}

#' Replace the existing sensors/topology tab with the asset-pack version.
ksl_tab_topology <- function(node) {
  has_data <- !is.null(node) && (!is.null(node$hardware) || !is.null(node$inventory) || !is.null(node$ssh$inventory))
  if (!has_data) {
    return(shiny::div(class = "ksl-empty", shiny::strong("No hardware data for topology.")))
  }
  inv <- ksl_normalize_inventory(node)
  shiny::div(class = "ksl-topology ksl-topology-fullscreen",
    ksl_asset_header(inv, node),
    shiny::div(class = "ksl-topology-canvas",
               ksl_build_asset_svg(node)))
}
