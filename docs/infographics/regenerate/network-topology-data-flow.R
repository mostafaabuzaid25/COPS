#!/usr/bin/env Rscript
# Generate docs/infographics/network-topology-data-flow.svg.
# Current architecture: node HTTP exporter first; SNMP provider is future work.

out_file <- file.path(dirname(dirname(getwd())), "infographics", "network-topology-data-flow.svg")
if (Sys.getenv("COPS_INF_OUT") != "") out_file <- Sys.getenv("COPS_INF_OUT")

steps <- list(
  list(title = "Node HTTP Exporter",
       desc = "Local /sys + ip/ethtool/bridge/bonding/nmcli/resolv.conf/hostname/lldp evidence"),
  list(title = "Network Normalization",
       desc = "R/network.R parses interface, link, route, gateway, VLAN, BMC and LLDP evidence"),
  list(title = "Subnet / Interface / Route Model",
       desc = "Per-node and global tables, CIDR classification, indexes, tree_index and findings maps"),
  list(title = "Lightweight Flow Model",
       desc = "Cached NOC flow, lazy subnet children, tables and health findings"),
  list(title = "Dashboard + Topology + Tables + Reports",
       desc = "Current model is node-evidence first; switch/PDU/UPS SNMP polling is not implemented yet")
)

W <- 100
H <- 120
desc_width <- 48
line_height <- 2.2
pad_y <- 1.4
box_w <- 80
title_cex <- 0.9
desc_cex <- 0.65

wrap_text <- function(text, width = desc_width) {
  if (!nzchar(text)) return(character())
  strwrap(text, width = width)
}

box_height <- function(desc) {
  desc_lines <- wrap_text(desc)
  (1 + 0.4 + max(length(desc_lines), 0.5)) * line_height + 2 * pad_y
}

heights <- vapply(steps, function(s) box_height(s$desc), numeric(1))
arrow_h <- 4
total_h <- sum(heights) + arrow_h * (length(steps) - 1)
y_top <- (H + total_h) / 2

svg(out_file, width = 8, height = 10)
par(mai = c(0, 0, 0, 0))
plot.new()
plot.window(xlim = c(0, W), ylim = c(0, H), xaxs = "i", yaxs = "i")

draw_box <- function(x, y, title, desc, fill = "#f2f2f2", border = "#333333") {
  desc_lines <- wrap_text(desc)
  h <- box_height(desc)
  rect(x - box_w/2, y - h/2, x + box_w/2, y + h/2,
       col = fill, border = border, lwd = 0.8)
  text(x, y + h/2 - pad_y - line_height/2, title,
       cex = title_cex, font = 2, adj = c(0.5, 0.5))
  if (length(desc_lines)) {
    for (i in seq_along(desc_lines)) {
      text(x, y + h/2 - pad_y - line_height * (1.5 + i),
           desc_lines[i], cex = desc_cex, adj = c(0.5, 0.5))
    }
  }
  h
}

x <- W / 2
y <- y_top
for (i in seq_along(steps)) {
  h <- draw_box(x, y, steps[[i]]$title, steps[[i]]$desc)
  if (i < length(steps)) {
    y_bottom <- y - h/2
    arrows(x, y_bottom, x, y_bottom - arrow_h,
           code = 2, length = 0.08, lwd = 0.8, col = "#333333")
    y <- y_bottom - arrow_h - heights[i + 1] / 2
  }
}

dev.off()

svg_lines <- readLines(out_file)
idx <- grep("^<svg ", svg_lines)
if (length(idx) > 0) {
  svg_lines <- append(svg_lines, "<title>Network topology data flow</title>", after = idx[1])
  writeLines(svg_lines, out_file)
}

message("Wrote ", out_file)
